import 'dart:io';
import 'dart:ui' show ImageByteFormat;

import 'package:bb_client/app.dart';
import 'package:bb_client/ui/chat/chat_composer.dart';
import 'package:bb_client/ui/chat/chat_page.dart';
import 'package:bb_client/ui/chat/users_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as raster;

import '../test/support/application_chat_fixture.dart';
import '../test/support/fake_profile_gateway.dart';

/// Renders the production list and transcript widgets on the Linux engine with
/// two class-identical group summaries from an application-API test fixture.
Future<void> runApplicationChatProbe(WidgetTester tester) async {
  final fixture = ApplicationChatFixture();
  addTearDown(fixture.chat.dispose);
  fixture.disabled[appOtherGroup] = 'unpaired';
  final profile = FakeProfileGateway();
  final GlobalKey frame = GlobalKey();
  final String? artifactDir = Platform.environment['BB_DEA546_SCREENSHOTS'];
  tester.view.physicalSize = const Size(900, 720);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);

  Future<void> capture(String name, {Rect? crop}) async {
    if (artifactDir == null) return;
    final boundary =
        frame.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final image = await boundary.toImage();
    try {
      final png = (await image.toByteData(format: ImageByteFormat.png))!;
      final bytes = png.buffer.asUint8List();
      final cropped = crop == null
          ? bytes
          : raster.encodePng(
              raster.copyCrop(
                raster.decodePng(bytes)!,
                x: crop.left.round(),
                y: crop.top.round(),
                width: crop.width.round(),
                height: crop.height.round(),
              ),
            );
      await File('$artifactDir/$name.png').writeAsBytes(cropped);
    } finally {
      image.dispose();
    }
  }

  await tester.pumpWidget(
    RepaintBoundary(
      key: frame,
      child: MaterialApp(
        theme: buildAppTheme(),
        home: Builder(
          builder: (context) => Scaffold(
            appBar: AppBar(title: const Text('消息')),
            body: UsersListView(
              chat: fixture.chat,
              groups: fixture.groups,
              shared: fixture.shared,
              profile: profile,
              onOpenChat: (_) async {},
              onOpenGroup: (group) => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => ChatPage(
                    group: group,
                    chat: fixture.chat,
                    shared: fixture.shared,
                    groups: fixture.groups,
                    profile: profile,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  final Finder local = find.byKey(UsersListView.groupRowKey(appLocalGroup));
  final Finder other = find.byKey(UsersListView.groupRowKey(appOtherGroup));
  expect(tester.widget(local).runtimeType, tester.widget(other).runtimeType);
  await capture('groups-list');
  await capture('local-group-row', crop: tester.getRect(local));
  await capture('other-group-row', crop: tester.getRect(other));
  await tester.tap(other);
  await tester.pumpAndSettle();
  expect(find.text(appStatusText), findsOneWidget);
  expect(find.text('今晚七点见'), findsOneWidget);
  expect(
    tester.widget<ChatComposer>(find.byType(ChatComposer)).enabled,
    isFalse,
  );
  await capture('group-readonly');
  await tester.pageBack();
  await tester.pumpAndSettle();
  await tester.tap(local);
  await tester.pumpAndSettle();
  expect(find.text('今晚七点见'), findsOneWidget);
  expect(
    tester.widget<ChatComposer>(find.byType(ChatComposer)).enabled,
    isTrue,
  );
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pumpAndSettle();
}
