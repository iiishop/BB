import 'dart:async';

import 'package:bb_client/models/auth_models.dart';
import 'package:bb_client/models/space_models.dart';
import 'package:bb_client/ui/space/space_compose_page.dart';
import 'package:bb_client/ui/space/space_detail_view.dart';
import 'package:bb_client/ui/space/space_gateway.dart';
import 'package:bb_client/ui/space/space_image_viewer.dart';
import 'package:bb_client/ui/space/space_lists_view.dart';
import 'package:bb_client/ui/space/space_page.dart';
import 'package:bb_client/ui/space/space_widgets.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_space_gateway.dart';
import 'support/space_fixtures.dart';
import 'support/space_test_harness.dart';

FakeSpaceGateway gatewayWith(List<SpacePost> posts) {
  final FakeSpaceGateway gateway = FakeSpaceGateway();
  for (final SpacePost post in posts) {
    gateway.posts[post.postId] = post;
  }
  gateway.postPages[''] = spacePagePost(posts);
  return gateway;
}

void main() {
  testWidgets('locked square card exposes follow without post actions', (
    tester,
  ) async {
    final loader = SpaceImageLoader(FakeSpaceGateway());
    addTearDown(loader.dispose);
    var followed = false;
    const locked = SpaceLockedFeedPost(
      postId: 'locked',
      author: SpaceAuthor(account: '10000002', username: '林午', avatarUrl: ''),
      createdAt: '2026-12-06T04:10:00Z',
      canFollow: true,
    );
    void forbidden() => fail('locked cards cannot expose post actions');
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: 390,
              child: SpacePostCard(
                post: locked,
                loader: loader,
                feedStyle: true,
                following: false,
                onFollow: () => followed = true,
                onOpen: forbidden,
                onOpenReference: forbidden,
                onLike: forbidden,
                onComment: forbidden,
                onRepost: forbidden,
                onOpenImage: (_, _) => forbidden(),
              ),
            ),
          ),
        ),
      ),
    );
    expect(find.text('林午'), findsOneWidget);
    expect(find.text('仅粉丝可见'), findsOneWidget);
    for (final reserved in ['body', 'like', 'comment', 'repost', 'visitors']) {
      expect(find.byKey(Key('space-post-$reserved-locked')), findsNothing);
    }
    await tester.tap(find.byKey(const Key('space-post-follow-locked')));
    expect(followed, isTrue);
  });
  testWidgets('feed shows loading then contract-valid posts', (
    WidgetTester tester,
  ) async {
    final FakeSpaceGateway gateway = gatewayWith(<SpacePost>[
      spacePost(postId: 'post-1', text: '第一条'),
      spacePost(postId: 'post-2', text: '第二条', viewCount: 12),
    ]);
    await pumpSpacePage(tester, gateway: gateway, settle: false);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('space-post-post-1')), findsOneWidget);
    expect(find.byKey(const Key('space-post-post-2')), findsOneWidget);
    expect(find.text('浏览 12'), findsOneWidget);
  });

  testWidgets('feed replaces the in-flight spinner when motion is reduced', (
    WidgetTester tester,
  ) async {
    final Completer<void> gate = Completer<void>();
    final FakeSpaceGateway gateway =
        gatewayWith([spacePost(postId: 'after-loading', text: '已加载')])
          ..holdListPosts = true
          ..listPostsGate = gate;
    final semantics = tester.ensureSemantics();
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    try {
      await pumpSpacePage(tester, gateway: gateway, settle: false);
      expect(find.byType(CircularProgressIndicator), findsOneWidget);

      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      await tester.pump();
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.byIcon(Icons.hourglass_top_rounded), findsOneWidget);
      expect(find.bySemanticsLabel('正在加载'), findsOneWidget);

      gate.complete();
      await tester.pumpAndSettle();
      expect(find.byIcon(Icons.hourglass_top_rounded), findsNothing);
      expect(find.text('已加载'), findsOneWidget);
    } finally {
      semantics.dispose();
    }
  });

  testWidgets('pagination stays named and disabled while a page is pending', (
    WidgetTester tester,
  ) async {
    final FakeSpaceGateway gateway = FakeSpaceGateway();
    gateway.postPages[''] = spacePagePost(
      [spacePost(postId: 'first-page')],
      nextCursor: 'c1',
      hasMore: true,
    );
    gateway.postPages['c1'] = spacePagePost([
      spacePost(postId: 'second-page', text: '第二页'),
      const SpaceLockedFeedPost(
        postId: 'locked-continuation',
        author: SpaceAuthor(account: '10000003', username: '林午', avatarUrl: ''),
        createdAt: '2026-12-06T04:10:00Z',
        canFollow: true,
      ),
    ]);
    final semantics = tester.ensureSemantics();
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    try {
      await pumpSpacePage(tester, gateway: gateway);
      final Finder button = find.byKey(SpacePage.loadMoreKey);
      expect(tester.getSemantics(button).label, '加载更多说说');

      final Completer<void> gate = Completer<void>();
      gateway
        ..holdListPosts = true
        ..listPostsGate = gate;
      await tester.tap(button);
      await tester.pump();
      expect(tester.getSemantics(button).label, '正在加载更多说说');
      expect(tester.widget<OutlinedButton>(button).onPressed, isNull);
      expect(find.byType(CircularProgressIndicator), findsOneWidget);

      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      await tester.pump();
      expect(tester.getSemantics(button).label, '正在加载更多说说');
      expect(find.bySemanticsLabel('正在加载更多说说'), findsOneWidget);
      expect(find.byIcon(Icons.hourglass_top_rounded), findsOneWidget);
      expect(tester.widget<OutlinedButton>(button).onPressed, isNull);
      await tester.tap(button);
      expect(gateway.postCursors, [null, 'c1']);

      gate.complete();
      await tester.pumpAndSettle();
      expect(find.text('第二页'), findsOneWidget);
      final locked = find.byKey(const Key('space-post-locked-continuation'));
      await tester.ensureVisible(locked);
      expect(
        find.descendant(of: locked, matching: find.text('仅粉丝可见')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: locked, matching: find.text('关注')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('space-post-body-locked-continuation')),
        findsNothing,
      );
      expect(button, findsNothing);
    } finally {
      semantics.dispose();
    }
  });

  testWidgets('empty, offline and old-server states are distinct', (
    WidgetTester tester,
  ) async {
    final FakeSpaceGateway empty = FakeSpaceGateway();
    await pumpSpacePage(tester, gateway: empty);
    expect(find.text('还没有说说'), findsOneWidget);

    final FakeSpaceGateway offline = FakeSpaceGateway();
    offline.failNext('list_posts', upstreamUnavailable);
    await pumpSpacePage(
      tester,
      gateway: offline,
      pageKey: const Key('offline-space'),
    );
    expect(find.byKey(SpacePage.retryKey), findsOneWidget);
    expect(find.text('暂时无法连接服务器'), findsOneWidget);

    final FakeSpaceGateway old = FakeSpaceGateway();
    old.failNext(
      'overview',
      const AuthFailure(
        status: 404,
        code: 'unsupported_space',
        message: 'unsupported',
      ),
    );
    old.failNext(
      'list_posts',
      const AuthFailure(
        status: 404,
        code: 'unsupported_space',
        message: 'unsupported',
      ),
    );
    await pumpSpacePage(tester, gateway: old, pageKey: const Key('old-space'));
    expect(find.byKey(SpacePage.capabilityKey), findsOneWidget);
    expect(find.text('当前服务器不支持 BB 空间'), findsOneWidget);
  });

  testWidgets('long body clamps at four lines and opens detail', (
    WidgetTester tester,
  ) async {
    final FakeSpaceGateway gateway = gatewayWith(<SpacePost>[
      spacePost(postId: 'post-long', text: '海风' * 220),
    ]);
    await pumpSpacePage(tester, gateway: gateway);
    final Key expand = Key('space-post-expand-post-long');
    expect(find.byKey(expand), findsOneWidget);
    await tester.tap(find.byKey(expand));
    await tester.pumpAndSettle();
    expect(find.byKey(SpaceDetailView.detailKey), findsOneWidget);
    expect(find.byKey(SpaceDetailView.bodyKey), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('body tap opens detail; action taps do not', (
    WidgetTester tester,
  ) async {
    final FakeSpaceGateway gateway = gatewayWith(<SpacePost>[
      spacePost(postId: 'post-1', likeCount: 1),
    ]);
    await pumpSpacePage(tester, gateway: gateway);
    await tester.tap(find.byKey(const Key('space-post-like-post-1')));
    await tester.pumpAndSettle();
    expect(find.byKey(SpaceDetailView.detailKey), findsNothing);
    expect(gateway.likeCalls.single.liked, isTrue);
    expect(
      tester.widget<SpacePostCard>(find.byType(SpacePostCard)).post.likeCount,
      2,
    );
    expect(find.text('2'), findsWidgets);

    await tester.tap(find.byKey(const Key('space-post-body-post-1')));
    await tester.pumpAndSettle();
    expect(find.byKey(SpaceDetailView.detailKey), findsOneWidget);
    expect(gateway.getPostCalls.single.postId, 'post-1');
    expect(gateway.getPostCalls.single.visitId, isNotNull);
    expect(gateway.markReadCalls.single, <String>['post-1']);
  });

  testWidgets('image grid previews nine with hidden count and no fake gaps', (
    WidgetTester tester,
  ) async {
    final List<SpaceImage> ten = <SpaceImage>[
      for (int i = 0; i < 10; i++)
        spaceImage(imageId: 'img-$i', filename: '$i.png'),
    ];
    final FakeSpaceGateway gateway = gatewayWith(<SpacePost>[
      spacePost(postId: 'post-many', images: ten),
    ]);
    await pumpSpacePage(tester, gateway: gateway);
    for (int i = 0; i < 9; i++) {
      expect(find.byKey(Key('space-image-img-$i')), findsOneWidget);
    }
    expect(find.byKey(const Key('space-image-img-9')), findsNothing);
    expect(find.byKey(const Key('space-image-more')), findsOneWidget);
    expect(find.text('+1'), findsOneWidget);

    final FakeSpaceGateway seven = gatewayWith(<SpacePost>[
      spacePost(
        postId: 'post-seven',
        images: <SpaceImage>[
          for (int i = 0; i < 7; i++) spaceImage(imageId: 'seven-$i'),
        ],
      ),
    ]);
    await pumpSpacePage(
      tester,
      gateway: seven,
      pageKey: const Key('seven-space'),
    );
    for (int i = 0; i < 7; i++) {
      expect(find.byKey(Key('space-image-seven-$i')), findsOneWidget);
    }
    expect(find.byKey(const Key('space-image-more')), findsNothing);
  });

  testWidgets('feed scroll position survives an open/close detail', (
    WidgetTester tester,
  ) async {
    final FakeSpaceGateway gateway = gatewayWith(<SpacePost>[
      for (int i = 0; i < 18; i++)
        spacePost(postId: 'post-$i', text: '第 $i 条说说'),
    ]);
    await pumpSpacePage(tester, gateway: gateway);
    final Finder feed = find.byKey(SpacePage.feedListKey);
    final Finder scrollable = find.descendant(
      of: feed,
      matching: find.byType(Scrollable),
    );
    final Finder target = find.byKey(const Key('space-post-body-post-5'));
    await tester.scrollUntilVisible(target, 220, scrollable: scrollable);
    await tester.pumpAndSettle();
    final double before = tester
        .state<ScrollableState>(scrollable)
        .position
        .pixels;
    expect(before, greaterThan(0));

    expect(target.hitTestable(), findsOneWidget);
    await tester.tap(target);
    await tester.pumpAndSettle();
    expect(find.byKey(SpaceDetailView.detailKey), findsOneWidget);
    await tester.tap(find.byKey(SpaceDetailView.closeKey));
    await tester.pumpAndSettle();
    final double after = tester
        .state<ScrollableState>(
          find.descendant(
            of: find.byKey(SpacePage.feedListKey),
            matching: find.byType(Scrollable),
          ),
        )
        .position
        .pixels;
    expect(after, before);
  });

  for (final int total in <int>[1, 2, 3, 5]) {
    testWidgets('feed shows v5 preview for $total comments', (
      WidgetTester tester,
    ) async {
      const String postId = 'post-preview';
      final List<SpaceComment> roots = <SpaceComment>[
        for (int i = 1; i <= (total == 5 ? 4 : total); i++)
          spaceComment(commentId: 'root-$i', postId: postId, text: '长评论' * 50),
      ];
      final SpaceComment reply = spaceComment(
        commentId: 'reply-2',
        postId: postId,
        rootId: roots.length > 1 ? roots[1].commentId : roots.first.commentId,
        replyToId: roots.length > 1
            ? roots[1].commentId
            : roots.first.commentId,
        replyToAuthor: spaceAuthor(username: '回复对象'),
        text: '这是需要优先预览的回复',
      );
      final FakeSpaceGateway gateway = gatewayWith(<SpacePost>[
        spacePost(
          postId: postId,
          commentCount: total,
          rootCount: roots.length,
          previewComments: <SpaceBranch>[
            for (final SpaceComment root in roots)
              spaceBranch(
                root: root,
                replies: total == 5 && root.commentId == reply.rootId
                    ? <SpaceComment>[reply]
                    : const <SpaceComment>[],
              ),
          ],
        ),
      ]);
      await pumpSpacePage(tester, gateway: gateway);
      final Finder preview = find.byKey(
        const Key('space-feed-preview-$postId'),
      );
      final Finder all = find.byKey(
        const Key('space-feed-preview-all-$postId'),
      );
      final String? secondId = switch (total) {
        1 => null,
        5 => 'reply-2',
        _ => 'root-2',
      };
      final List<Text> rows = tester
          .widgetList<Text>(
            find.descendant(of: preview, matching: find.byType(Text)),
          )
          .where((Text row) => row.textSpan != null)
          .toList();
      expect(rows.map((Text row) => row.key), <Key>[
        const Key('space-feed-preview-comment-root-1'),
        if (secondId != null) Key('space-feed-preview-comment-$secondId'),
      ]);
      for (final Text row in rows) {
        expect(row.maxLines, 1);
        expect(row.overflow, TextOverflow.ellipsis);
      }
      if (total == 5) {
        expect(rows.last.textSpan!.toPlainText(), contains('回复 回复对象'));
      }
      if (total < 3) {
        expect(all, findsNothing);
      } else {
        expect(tester.widget<Text>(all).data, '查看全部 $total 条评论');
        await tester.ensureVisible(all);
        await tester.pumpAndSettle();
        expect(all.hitTestable(), findsOneWidget);
        await tester.tap(all);
        await tester.pumpAndSettle();
        expect(find.byKey(SpaceDetailView.detailKey), findsOneWidget);
        expect(gateway.getPostCalls.single.postId, postId);
        await tester.tap(find.byKey(SpaceDetailView.closeKey));
        await tester.pumpAndSettle();
        expect(preview, findsOneWidget);
      }
    });
  }

  for (final (int count, int columns, double ratio) in <(int, int, double)>[
    (1, 1, 16 / 10),
    (2, 2, 4 / 3),
    (4, 2, 1),
    (6, 3, 1),
  ]) {
    testWidgets('feed media keeps its approved $count-image grid', (
      WidgetTester tester,
    ) async {
      final FakeSpaceGateway gateway = gatewayWith(<SpacePost>[
        spacePost(
          postId: 'media',
          text: '',
          images: <SpaceImage>[
            for (int i = 0; i < count; i++) spaceImage(imageId: 'img-$i'),
          ],
        ),
      ]);
      await pumpSpacePage(tester, gateway: gateway);
      expect(find.byKey(const Key('space-post-body-media')), findsNothing);
      final Finder gridFinder = find.byKey(const Key('space-image-grid'));
      final GridView grid = tester.widget<GridView>(gridFinder);
      final SliverGridDelegateWithFixedCrossAxisCount layout =
          grid.gridDelegate as SliverGridDelegateWithFixedCrossAxisCount;
      expect(layout.crossAxisCount, columns);
      expect(layout.childAspectRatio, ratio);
      expect(find.byKey(const Key('space-image-img-0')), findsOneWidget);
    });
  }

  testWidgets('v5 fits long author and body at 320px and 130% text scale', (
    WidgetTester tester,
  ) async {
    tester.platformDispatcher.textScaleFactorTestValue = 1.3;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final String author = '山坡来信的很长昵称' * 5;
    final FakeSpaceGateway gateway = gatewayWith(<SpacePost>[
      spacePost(
        postId: 'narrow',
        author: spaceAuthor(account: spacePeerAccount, username: author),
        text: '无空格的很长正文' * 40,
        viewCount: 120,
      ),
    ]);
    await pumpSpacePage(tester, gateway: gateway, size: const Size(320, 740));
    final Finder title = find.text('BB 空间');
    final Finder name = find.text(author);
    expect(
      tester.renderObject<RenderParagraph>(title).didExceedMaxLines,
      isFalse,
    );
    expect(
      tester.renderObject<RenderParagraph>(name).didExceedMaxLines,
      isTrue,
    );
    expect(find.text('展开全文').hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('notification badge reflects unread interactions only', (
    WidgetTester tester,
  ) async {
    final FakeSpaceGateway gateway = gatewayWith(<SpacePost>[
      spacePost(postId: 'post-1'),
    ]);
    gateway.overviewResult = spaceOverview(
      unreadNotifications: 3,
      unreadPosts: 9,
    );
    gateway.notificationPage = spacePageNotification(<SpaceNotification>[
      spaceNotification(notificationId: 'n1', version: 2),
    ]);
    await pumpSpacePage(tester, gateway: gateway);
    expect(find.byKey(SpaceSectionHeader.notificationDotKey), findsOneWidget);

    await tester.tap(find.byKey(SpaceSectionHeader.notificationsKey));
    await tester.pumpAndSettle();
    expect(find.byKey(SpaceNotificationsView.viewKey), findsOneWidget);
    // Opening the list is not acknowledgement.
    expect(gateway.ackCalls, isEmpty);
    await tester.pump(const Duration(seconds: 1));
    expect(gateway.ackCalls, isEmpty);
  });

  testWidgets('publish entry opens the draft editor', (
    WidgetTester tester,
  ) async {
    final FakeSpaceGateway gateway = gatewayWith(<SpacePost>[
      spacePost(postId: 'post-1'),
    ]);
    await pumpSpacePage(tester, gateway: gateway);
    await tester.tap(find.byKey(SpaceSectionHeader.publishKey));
    await tester.pumpAndSettle();
    expect(find.byKey(SpaceComposePage.composeKey), findsOneWidget);
    expect(gateway.drafts, isNotEmpty);
  });
}
