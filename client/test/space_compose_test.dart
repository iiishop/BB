import 'dart:async';
import 'dart:typed_data';

import 'package:bb_client/models/auth_models.dart';
import 'package:bb_client/models/space_models.dart';
import 'package:bb_client/ui/space/space_compose_controller.dart';
import 'package:bb_client/ui/space/space_compose_page.dart';
import 'package:bb_client/ui/space/space_image_viewer.dart';
import 'package:bb_client/ui/space/space_local_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_space_gateway.dart';
import 'support/space_fixtures.dart';

class ComposeHarness {
  ComposeHarness(this.gateway);

  final FakeSpaceGateway gateway;
  late final SpaceLocalStore store = SpaceLocalStore(
    scopeKey: gateway.scopeKey,
  );
  String? popped;
  int opens = 0;

  Future<void> pump(
    WidgetTester tester, {
    String? draftId,
    SpacePost? reference,
    Future<PickedSpaceImage?> Function()? picker,
    SpaceImageLoader? images,
  }) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(useMaterial3: true),
        home: Scaffold(
          body: Builder(
            builder: (BuildContext context) => Center(
              child: TextButton(
                onPressed: () async {
                  opens += 1;
                  popped = await Navigator.of(context).push<String>(
                    MaterialPageRoute<String>(
                      builder: (BuildContext context) => SpaceComposePage(
                        gateway: gateway,
                        store: store,
                        images: images ?? SpaceImageLoader(gateway),
                        draftId: draftId,
                        referenceId: reference?.postId,
                        referencePost: reference,
                        picker: picker,
                      ),
                    ),
                  );
                },
                child: const Text('open-compose'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open-compose'));
    await tester.pumpAndSettle();
  }

  Future<void> type(WidgetTester tester, String text) async {
    await tester.enterText(find.byKey(SpaceComposePage.textKey), text);
    await tester.pump(const Duration(milliseconds: 800));
    await tester.pumpAndSettle();
  }
}

class _GatedDraftGateway extends FakeSpaceGateway {
  Completer<void>? readGate;

  @override
  Future<SpaceDraft> getDraft(String draftId) async {
    await readGate?.future;
    return super.getDraft(draftId);
  }
}

void main() {
  for (final (name, previouslyRead, remoteVersion) in [
    ('reopened at the same version', true, 3),
    ('reopened after another writer saves', true, 4),
    ('opened with no local baseline', false, 4),
  ]) {
    testWidgets('editing during reconciliation: $name', (tester) async {
      const id = 'draft-1';
      final image = spaceImage();
      final gateway = _GatedDraftGateway()
        ..drafts[id] = spaceDraft(
          draftId: id,
          version: 3,
          text: 'old text',
          images: [image],
        );
      final page = ComposeHarness(gateway);
      final field = find.byKey(SpaceComposePage.textKey);
      final publish = find.byKey(SpaceComposePage.publishKey);
      if (previouslyRead) {
        await page.pump(tester, draftId: id);
        await tester.tap(find.byKey(SpaceComposePage.closeKey));
        await tester.pumpAndSettle();
        expect(page.store.draft(id)?.dirty, isFalse);
        expect(page.store.draft(id)?.version, 3);
      }

      final remoteText = remoteVersion == 3 ? 'old text' : 'other writer';
      gateway.drafts[id] = spaceDraft(
        draftId: id,
        version: remoteVersion,
        text: remoteText,
        images: [image],
      );
      final gate = Completer<void>();
      gateway.readGate = gate;
      await page.pump(tester, draftId: id);
      await tester.enterText(field, 'local edit');
      await tester.pump(const Duration(seconds: 2));
      expect(gateway.updateOperationIds, isEmpty);
      expect(tester.widget<FilledButton>(publish).onPressed, isNull);
      expect(find.byKey(SpaceComposePage.discardKey), findsNothing);

      gate.complete();
      await tester.pump();
      await tester.pump(const Duration(seconds: 2));
      await tester.pumpAndSettle();

      if (remoteVersion == 3) {
        expect(gateway.updateOperationIds, hasLength(1));
        expect(gateway.drafts[id]!.text, 'local edit');
        expect(gateway.drafts[id]!.images.single.imageId, image.imageId);
        expect(find.text('已保存到服务器'), findsOneWidget);
        return;
      }
      expect(gateway.drafts[id]!.text, 'other writer');
      expect(gateway.drafts[id]!.version, 4);
      expect(gateway.updateOperationIds, isEmpty);
      expect(tester.widget<TextField>(field).controller!.text, 'local edit');
      expect(find.byKey(SpaceComposePage.conflictKey), findsOneWidget);
      expect(tester.widget<FilledButton>(publish).onPressed, isNull);
      expect(page.store.draft(id)?.version, previouslyRead ? 3 : null);

      // A second open may not silently make the conflicting version writable.
      await tester.tap(find.byKey(SpaceComposePage.closeKey));
      await tester.pumpAndSettle();
      await tester.tap(find.text('open-compose'));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 2));
      expect(tester.widget<TextField>(field).controller!.text, 'local edit');
      expect(gateway.updateOperationIds, isEmpty);

      gateway.failNext('get_draft', upstreamTimeout);
      await tester.tap(find.byKey(SpaceComposePage.reloadServerKey));
      await tester.pumpAndSettle();
      await page.type(tester, 'local edit after the reload timed out');
      expect(gateway.drafts[id]!.text, 'other writer');
      expect(gateway.updateOperationIds, isEmpty);
      expect(find.byKey(SpaceComposePage.conflictKey), findsOneWidget);
      expect(tester.widget<FilledButton>(publish).onPressed, isNull);

      await tester.tap(find.byKey(SpaceComposePage.reloadServerKey));
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(field).controller!.text, 'other writer');
      expect(gateway.updateOperationIds, isEmpty);
      await page.type(tester, 'edit after reviewing the server copy');
      expect(gateway.drafts[id]!.text, 'edit after reviewing the server copy');
      expect(gateway.updateOperationIds, hasLength(1));
    });
  }

  for (final advanced in [false, true]) {
    testWidgets(
      'new draft uses the creation receipt while its read waits (advanced=$advanced)',
      (tester) async {
        final gate = Completer<void>();
        final gateway = _GatedDraftGateway()..readGate = gate;
        final page = ComposeHarness(gateway);
        await page.pump(tester);
        final id = gateway.drafts.keys.single;
        final field = find.byKey(SpaceComposePage.textKey);
        await tester.enterText(field, 'first local input');
        if (advanced) {
          gateway.drafts[id] = spaceDraft(
            draftId: id,
            version: 2,
            text: 'other writer',
          );
        }
        expect(gateway.updateOperationIds, isEmpty);

        gate.complete();
        await tester.pump();
        await tester.pump(const Duration(seconds: 2));
        await tester.pumpAndSettle();

        expect(
          tester.widget<TextField>(field).controller!.text,
          'first local input',
        );
        expect(
          gateway.drafts[id]!.text,
          advanced ? 'other writer' : 'first local input',
        );
        expect(gateway.updateOperationIds, hasLength(advanced ? 0 : 1));
        expect(
          find.byKey(SpaceComposePage.conflictKey),
          advanced ? findsOneWidget : findsNothing,
        );
      },
    );
  }

  for (final timesOut in [false, true]) {
    testWidgets(
      'reopen restores unpublished input while draft read waits (timeout=$timesOut)',
      (tester) async {
        final gateway = _GatedDraftGateway()
          ..drafts['draft-1'] = spaceDraft(
            draftId: 'draft-1',
            version: 3,
            text: '服务端',
          );
        final harness = ComposeHarness(gateway);
        await harness.pump(tester, draftId: 'draft-1');
        await tester.enterText(
          find.byKey(SpaceComposePage.textKey),
          '本机尚未提交的输入',
        );
        await tester.tap(find.byKey(SpaceComposePage.closeKey));
        await tester.pumpAndSettle();
        expect(gateway.drafts['draft-1']!.text, '服务端');

        final gate = Completer<void>();
        gateway.readGate = gate;
        await harness.pump(tester, draftId: 'draft-1');
        final field = find.byKey(SpaceComposePage.textKey);
        final publish = find.byKey(SpaceComposePage.publishKey);
        expect(tester.widget<TextField>(field).controller!.text, '本机尚未提交的输入');
        expect(tester.widget<FilledButton>(publish).onPressed, isNull);
        expect(find.byKey(SpaceComposePage.discardKey), findsNothing);
        expect(find.text('已保存到服务器'), findsNothing);

        await tester.enterText(field, '对账期间追加的输入');
        await tester.pump(const Duration(milliseconds: 900));
        expect(gateway.updateOperationIds, isEmpty);
        expect(gateway.publishOperationIds, isEmpty);
        expect(gateway.drafts['draft-1']!.version, 3);
        expect(
          SpaceLocalStore(scopeKey: gateway.scopeKey).draft('draft-1'),
          isNull,
        );

        if (timesOut) {
          gate.completeError(upstreamTimeout);
        } else {
          gate.complete();
        }
        await tester.pumpAndSettle();
        expect(tester.widget<TextField>(field).controller!.text, '对账期间追加的输入');
        expect(find.text('已保存到服务器'), findsNothing);
        expect(
          tester.widget<FilledButton>(publish).onPressed == null,
          timesOut,
        );
        if (timesOut) {
          expect(find.byKey(SpaceComposePage.discardKey), findsNothing);
        } else {
          expect(find.byKey(SpaceComposePage.discardKey), findsOneWidget);
        }
        await tester.tap(find.byKey(SpaceComposePage.closeKey));
        await tester.pumpAndSettle();
      },
    );
  }

  testWidgets('draft autosaves, images reorder and publish returns a post id', (
    WidgetTester tester,
  ) async {
    final FakeSpaceGateway gateway = FakeSpaceGateway();
    final ComposeHarness harness = ComposeHarness(gateway);
    int picks = 0;
    final List<SpaceImage> catalog = <SpaceImage>[];
    await harness.pump(
      tester,
      picker: () async {
        picks += 1;
        final Uint8List bytes = spaceTinyPng;
        return PickedSpaceImage(bytes: bytes, filename: 'p$picks.png');
      },
    );
    expect(find.byKey(SpaceComposePage.composeKey), findsOneWidget);
    expect(find.text('已保存到服务器'), findsOneWidget);
    expect(gateway.drafts, hasLength(1));
    final String draftId = gateway.drafts.keys.single;

    // Empty original drafts cannot be published.
    final FilledButton publish = tester.widget<FilledButton>(
      find.byKey(SpaceComposePage.publishKey),
    );
    expect(publish.onPressed, isNull);

    await harness.type(tester, '今天的第一条说说');
    expect(find.text('已保存到服务器'), findsOneWidget);
    expect(gateway.drafts[draftId]!.text, '今天的第一条说说');

    await tester.tap(find.byKey(SpaceComposePage.addImageKey));
    await tester.pumpAndSettle();
    expect(gateway.drafts[draftId]!.images, hasLength(1));
    final String first = gateway.drafts[draftId]!.images.single.imageId;

    await tester.tap(find.byKey(SpaceComposePage.addImageKey));
    await tester.pumpAndSettle();
    expect(gateway.drafts[draftId]!.images, hasLength(2));
    final String second = gateway.drafts[draftId]!.images.last.imageId;
    catalog.addAll(gateway.drafts[draftId]!.images);

    // Explicit non-drag ordering is available on every platform.
    await tester.tap(find.byKey(const Key('space-compose-down-0')));
    await tester.pumpAndSettle();
    expect(
      gateway.drafts[draftId]!.images.map((SpaceImage i) => i.imageId),
      <String>[second, first],
    );

    final FilledButton enabled = tester.widget<FilledButton>(
      find.byKey(SpaceComposePage.publishKey),
    );
    expect(enabled.onPressed, isNotNull);
    await tester.tap(find.byKey(SpaceComposePage.publishKey));
    await tester.pumpAndSettle();
    expect(harness.popped, isNotNull);
    expect(gateway.posts.containsKey(harness.popped), isTrue);
    expect(gateway.posts[harness.popped]!.text, '今天的第一条说说');
    expect(gateway.drafts, isEmpty);
  });

  testWidgets('version conflict keeps local input instead of overwriting', (
    WidgetTester tester,
  ) async {
    final FakeSpaceGateway gateway = FakeSpaceGateway();
    final ComposeHarness harness = ComposeHarness(gateway);
    await harness.pump(tester);
    final String draftId = gateway.drafts.keys.single;
    // Another client commits a newer version.
    gateway.drafts[draftId] = spaceDraft(
      draftId: draftId,
      version: 2,
      text: '另一端的更新',
    );

    await harness.type(tester, '本机未同步输入');
    expect(find.byKey(SpaceComposePage.conflictKey), findsOneWidget);
    expect(gateway.drafts[draftId]!.text, '另一端的更新');
    final TextField field = tester.widget<TextField>(
      find.byKey(SpaceComposePage.textKey),
    );
    expect(field.controller!.text, '本机未同步输入');

    await tester.tap(find.byKey(SpaceComposePage.reloadServerKey));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<TextField>(find.byKey(SpaceComposePage.textKey))
          .controller!
          .text,
      '另一端的更新',
    );
    expect(find.text('已保存到服务器'), findsOneWidget);
  });

  testWidgets('in-flight save response never marks newer input saved', (
    WidgetTester tester,
  ) async {
    final FakeSpaceGateway gateway = FakeSpaceGateway();
    final SpaceLocalStore store = SpaceLocalStore(scopeKey: gateway.scopeKey);
    final SpaceComposeController controller = SpaceComposeController(
      gateway: gateway,
      store: store,
    );
    addTearDown(controller.dispose);
    await controller.start();

    gateway.updateDraftCommitted = Completer<void>();
    gateway.updateDraftGate = Completer<void>();
    controller.text.text = 'first edit';
    controller.onTextChanged();
    final Future<void> saving = controller.saveNow();
    await gateway.updateDraftCommitted!.future;
    // The user keeps typing before the accepted response returns.
    controller.text.text = 'latest edit';
    controller.onTextChanged();
    gateway.updateDraftGate!.complete();
    await saving;
    // The stale response must not label the newer snapshot saved; the
    // follow-up debounce save persists it.
    expect(controller.phase, DraftSavePhase.dirty);
    await tester.pump(const Duration(milliseconds: 700));

    expect(controller.phase, DraftSavePhase.saved);
    expect(gateway.drafts[controller.id!]!.text, 'latest edit');
    expect(controller.canPublish, isTrue);
    expect(await controller.publish(), isTrue);
    expect(gateway.posts[controller.publishedPostId!]!.text, 'latest edit');
  });

  test('reopened dirty buffer based on an older version is a conflict', () async {
    final FakeSpaceGateway gateway = FakeSpaceGateway();
    final SpaceOperation created = await gateway.createDraft(
      operationId: 'create',
      text: 'original',
    );
    final String draftId = created.resourceId!;
    await gateway.updateDraft(
      draftId: draftId,
      operationId: 'other-edit',
      expectedVersion: 1,
      text: 'other device edit',
      imageIds: <String>[],
    );
    final SpaceLocalStore store = SpaceLocalStore(scopeKey: gateway.scopeKey)
      ..saveDraft(
        draftId,
        const SpaceDraftBuffer(
          text: 'offline local edit',
          imageIds: <String>[],
          version: 1,
          serverText: 'original',
          dirty: true,
        ),
      );
    final SpaceComposeController controller = SpaceComposeController(
      gateway: gateway,
      store: store,
      draftId: draftId,
    );
    addTearDown(controller.dispose);

    await controller.start();
    await controller.saveNow();

    expect(controller.phase, DraftSavePhase.conflict);
    expect(controller.text.text, 'offline local edit');
    expect(controller.canPublish, isFalse);
    // The other writer's version is never silently replaced by stale input.
    expect(gateway.drafts[draftId]!.text, 'other device edit');
  });

  testWidgets('image removed while a save is in flight stays removed', (
    WidgetTester tester,
  ) async {
    final FakeSpaceGateway gateway = FakeSpaceGateway();
    final SpaceOperation created = await gateway.createDraft(
      operationId: 'create',
      text: 'initial',
    );
    final String draftId = created.resourceId!;
    await gateway.addImage(
      draftId: draftId,
      operationId: 'image',
      expectedVersion: 1,
      filename: 'test.png',
      bytes: spaceTinyPng,
    );
    final SpaceComposeController controller = SpaceComposeController(
      gateway: gateway,
      store: SpaceLocalStore(scopeKey: gateway.scopeKey),
      draftId: draftId,
    );
    addTearDown(controller.dispose);
    await controller.start();
    final String imageId = controller.images.single.imageId;

    gateway.updateDraftCommitted = Completer<void>();
    gateway.updateDraftGate = Completer<void>();
    controller.text.text = 'first saved edit';
    controller.onTextChanged();
    final Future<void> saving = controller.saveNow();
    await gateway.updateDraftCommitted!.future;
    await controller.removeImage(imageId);
    expect(controller.images, isEmpty);
    gateway.updateDraftGate!.complete();
    await saving;
    await tester.pump(const Duration(milliseconds: 700));

    // The older receipt carries the removed image; it must not restore it and
    // the follow-up save must delete it on the server.
    expect(controller.images, isEmpty);
    expect(gateway.drafts[draftId]!.images, isEmpty);
  });

  test('image upload confirmation keeps already-dirty text', () async {
    final FakeSpaceGateway gateway = FakeSpaceGateway();
    final SpaceComposeController controller = SpaceComposeController(
      gateway: gateway,
      store: SpaceLocalStore(scopeKey: gateway.scopeKey),
      picker: () async => PickedSpaceImage(
        bytes: spaceTinyPng,
        filename: 'p.png',
      ),
    );
    addTearDown(controller.dispose);
    await controller.start();
    controller.text.text = 'unsaved before image selection';
    controller.onTextChanged();
    await controller.addImage();

    expect(controller.images, hasLength(1));
    expect(controller.text.text, 'unsaved before image selection');
    await controller.saveNow();
    expect(
      gateway.drafts[controller.id!]!.text,
      'unsaved before image selection',
    );
  });

  testWidgets(
    'upload confirmation cannot adopt a newer external writer as baseline',
    (WidgetTester tester) async {
      final FakeSpaceGateway gateway = FakeSpaceGateway();
      final SpaceComposeController controller = SpaceComposeController(
        gateway: gateway,
        store: SpaceLocalStore(scopeKey: gateway.scopeKey),
        picker: () async => PickedSpaceImage(
          bytes: spaceTinyPng,
          filename: 'p.png',
        ),
      );
      addTearDown(controller.dispose);
      await controller.start();
      controller.text.text = 'pending local text';
      controller.onTextChanged();

      gateway.addImageCommitted = Completer<SpaceOperation>();
      gateway.addImageGate = Completer<void>();
      final Future<void> uploading = controller.addImage();
      final SpaceOperation receipt = await gateway.addImageCommitted!.future;
      final String draftId = controller.id!;
      final SpaceDraft afterUpload = await gateway.getDraft(draftId);
      expect(afterUpload.version, receipt.resourceVersion);
      // Another client commits after our upload was accepted but before its
      // receipt reaches the controller.
      await gateway.updateDraft(
        draftId: draftId,
        operationId: 'other-client',
        expectedVersion: afterUpload.version,
        text: 'other client committed',
        imageIds: afterUpload.images.map((SpaceImage i) => i.imageId).toList(),
      );
      gateway.addImageGate!.complete();
      await uploading;
      await tester.pump(const Duration(milliseconds: 700));

      expect(gateway.drafts[draftId]!.text, 'other client committed');
      expect(controller.text.text, 'pending local text');
      expect(controller.phase, DraftSavePhase.conflict);
    },
  );

  test(
    'failed upload confirmation retry keeps a removed image removed',
    () async {
      final FakeSpaceGateway gateway = FakeSpaceGateway();
      final SpaceOperation created = await gateway.createDraft(
        operationId: 'create',
        text: 'initial',
      );
      final String draftId = created.resourceId!;
      await gateway.addImage(
        draftId: draftId,
        operationId: 'image-a',
        expectedVersion: 1,
        filename: 'a.png',
        bytes: spaceTinyPng,
      );
      final SpaceComposeController controller = SpaceComposeController(
        gateway: gateway,
        store: SpaceLocalStore(scopeKey: gateway.scopeKey),
        draftId: draftId,
        picker: () async => PickedSpaceImage(
          bytes: spaceTinyPng,
          filename: 'b.png',
        ),
      );
      addTearDown(controller.dispose);
      await controller.start();
      final String removedId = controller.images.single.imageId;

      gateway.addImageCommitted = Completer<SpaceOperation>();
      gateway.addImageGate = Completer<void>();
      final Future<void> uploading = controller.addImage();
      await gateway.addImageCommitted!.future;
      await controller.removeImage(removedId);
      expect(controller.images, isEmpty);
      expect(controller.phase, DraftSavePhase.conflict);

      // The first confirmation read fails; the retry must still reconcile
      // against the image intent captured when the upload was admitted.
      gateway.failNext('get_draft', upstreamUnavailable);
      gateway.addImageGate!.complete();
      await uploading;
      expect(controller.pending.single.uploaded, isTrue);
      await controller.retryUpload(controller.pending.single);

      expect(
        controller.images.any((SpaceImage i) => i.imageId == removedId),
        isFalse,
      );
    },
  );

  testWidgets('offline input stays local and survives reopening the draft', (
    WidgetTester tester,
  ) async {
    final FakeSpaceGateway gateway = FakeSpaceGateway();
    final ComposeHarness harness = ComposeHarness(gateway);
    await harness.pump(tester);
    final String draftId = gateway.drafts.keys.single;
    gateway.failNext('update_draft', upstreamUnavailable);

    await harness.type(tester, '离线时写下的内容');
    expect(find.text('离线：仅保存在本机'), findsOneWidget);
    expect(gateway.drafts[draftId]!.text, '');
    expect(harness.store.draft(draftId)!.text, '离线时写下的内容');
    await tester.tap(find.text('重试保存'));
    await tester.pumpAndSettle();
    expect(gateway.updateOperationIds.length, 2);
    expect(gateway.updateOperationIds.first, gateway.updateOperationIds.last);
    expect(find.text('已保存到服务器'), findsOneWidget);

    // Close and reopen the same draft: the unsynced text is still there.
    await tester.tap(find.byKey(SpaceComposePage.closeKey));
    await tester.pumpAndSettle();
    await harness.pump(tester, draftId: draftId);
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    final TextField reopened = tester.widget<TextField>(
      find.byKey(SpaceComposePage.textKey),
    );
    expect(reopened.controller!.text, '离线时写下的内容');
    expect(find.text('已保存到服务器'), findsOneWidget);
    expect(harness.store.draft(draftId)!.text, '离线时写下的内容');
  });

  testWidgets('repost can publish only a reference and keeps its source', (
    WidgetTester tester,
  ) async {
    final FakeSpaceGateway gateway = FakeSpaceGateway();
    final SpacePost source = spacePost(
      postId: 'post-source',
      text: '原说说内容',
      author: spaceAuthor(account: spacePeerAccount, username: 'bob'),
    );
    gateway.posts['post-source'] = source;
    final ComposeHarness harness = ComposeHarness(gateway);
    await harness.pump(tester, reference: source, draftId: null);
    final String draftId = gateway.drafts.keys.single;
    expect(gateway.drafts[draftId]!.referenceId, 'post-source');
    final FilledButton publish = tester.widget<FilledButton>(
      find.byKey(SpaceComposePage.publishKey),
    );
    expect(publish.onPressed, isNotNull);
    await tester.tap(find.byKey(SpaceComposePage.publishKey));
    await tester.pumpAndSettle();
    expect(gateway.posts[harness.popped]!.reference!.postId, 'post-source');
  });

  for (final afterReceipt in [false, true]) {
    testWidgets(
      'image retry preserves draft conflict (afterReceipt=$afterReceipt)',
      (tester) async {
        const id = 'draft-1';
        final gateway = FakeSpaceGateway()
          ..drafts[id] = spaceDraft(draftId: id, version: 3, text: 'previous');
        final page = ComposeHarness(gateway);
        final field = find.byKey(SpaceComposePage.textKey);
        final conflict = find.byKey(SpaceComposePage.conflictKey);
        final addImage = find.byKey(SpaceComposePage.addImageKey);
        final retry = find.byKey(const Key('space-compose-retry-retry.png'));
        await page.pump(tester, draftId: id);
        await tester.enterText(field, 'unsaved local text');
        await tester.tap(find.byKey(SpaceComposePage.closeKey));
        await tester.pumpAndSettle();

        gateway.drafts[id] = spaceDraft(
          draftId: id,
          version: 4,
          text: 'other writer',
        );
        await page.pump(
          tester,
          draftId: id,
          picker: () async =>
              PickedSpaceImage(bytes: spaceTinyPng, filename: 'retry.png'),
        );
        expect(conflict, findsOneWidget);
        expect(gateway.updateOperationIds, isEmpty);

        if (afterReceipt) {
          gateway.addImageCommitted = Completer<SpaceOperation>();
          gateway.addImageGate = Completer<void>();
          await tester.tap(addImage);
          await tester.pump();
          expect(gateway.addImageCommitted!.isCompleted, isTrue);
          gateway.failNext('get_draft', upstreamUnavailable);
          gateway.addImageGate!.complete();
          await tester.pumpAndSettle();

          // A failed confirmation retry must keep the same conflict and offer
          // another read without resending the already committed upload.
          expect(conflict, findsOneWidget);
          gateway.failNext('get_draft', upstreamUnavailable);
          await tester.ensureVisible(retry);
          await tester.tap(retry);
          await tester.pumpAndSettle();
        } else {
          gateway.failNext('add_image', upstreamUnavailable);
          await tester.tap(addImage);
          await tester.pumpAndSettle();
        }
        expect(retry, findsOneWidget);
        expect(conflict, findsOneWidget);
        expect(
          tester.widget<TextField>(field).controller!.text,
          'unsaved local text',
        );
        expect(
          tester
              .widget<FilledButton>(find.byKey(SpaceComposePage.publishKey))
              .onPressed,
          isNull,
        );
        expect(gateway.updateOperationIds, isEmpty);

        await tester.ensureVisible(retry);
        await tester.tap(retry);
        await tester.pumpAndSettle();
        await tester.pump(const Duration(seconds: 2));
        await tester.pumpAndSettle();

        expect(gateway.drafts[id]!.text, 'other writer');
        expect(gateway.updateOperationIds, isEmpty);
        expect(
          tester.widget<TextField>(field).controller!.text,
          'unsaved local text',
        );
        expect(conflict, findsOneWidget);
        expect(find.text('草稿已在别处更新；本机输入已保留，不会被覆盖'), findsOneWidget);
        expect(retry, findsNothing);
        expect(gateway.addImageOperationIds, hasLength(afterReceipt ? 1 : 2));
        expect(gateway.drafts[id]!.images.single.filename, 'retry.png');
        expect(gateway.drafts[id]!.version, 5);
        expect(page.store.draft(id)?.version, 3);

        await tester.tap(find.byKey(SpaceComposePage.closeKey));
        await tester.pumpAndSettle();
        await tester.tap(find.text('open-compose'));
        await tester.pumpAndSettle();
        expect(conflict, findsOneWidget);
        expect(
          tester.widget<TextField>(field).controller!.text,
          'unsaved local text',
        );
        expect(gateway.updateOperationIds, isEmpty);

        await tester.ensureVisible(
          find.byKey(SpaceComposePage.reloadServerKey),
        );
        await tester.tap(find.byKey(SpaceComposePage.reloadServerKey));
        await tester.pumpAndSettle();
        expect(
          tester.widget<TextField>(field).controller!.text,
          'other writer',
        );
        expect(conflict, findsNothing);
        await page.type(tester, 'intentionally edited after reload');
        expect(gateway.drafts[id]!.text, 'intentionally edited after reload');
      },
    );
  }

  testWidgets('upload failure blocks publishing until retry succeeds', (
    WidgetTester tester,
  ) async {
    final FakeSpaceGateway gateway = FakeSpaceGateway();
    final ComposeHarness harness = ComposeHarness(gateway);
    await harness.pump(
      tester,
      picker: () async =>
          PickedSpaceImage(bytes: spaceTinyPng, filename: 'retry.png'),
    );
    final field = find.byKey(SpaceComposePage.textKey);
    await tester.enterText(field, 'ordinary draft edit');
    gateway.failNext('add_image', upstreamUnavailable);
    await tester.tap(find.byKey(SpaceComposePage.addImageKey));
    await tester.pumpAndSettle();
    expect(find.text('上传失败'), findsOneWidget);
    expect(
      tester
          .widget<FilledButton>(find.byKey(SpaceComposePage.publishKey))
          .onPressed,
      isNull,
    );

    await tester.tap(find.byKey(const Key('space-compose-retry-retry.png')));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(find.text('上传失败'), findsNothing);
    expect(find.byKey(SpaceComposePage.conflictKey), findsNothing);
    final draft = gateway.drafts.values.single;
    expect(draft.text, 'ordinary draft edit');
    expect(draft.images.single.filename, 'retry.png');
    expect(gateway.updateOperationIds, hasLength(1));
    expect(gateway.addImageOperationIds.length, 2);
    expect(
      gateway.addImageOperationIds.first,
      gateway.addImageOperationIds.last,
    );
    expect(
      tester
          .widget<FilledButton>(find.byKey(SpaceComposePage.publishKey))
          .onPressed,
      isNotNull,
    );
  });

  testWidgets('draft creation retries with the same operation id', (
    WidgetTester tester,
  ) async {
    final FakeSpaceGateway gateway = FakeSpaceGateway();
    final ComposeHarness harness = ComposeHarness(gateway);
    gateway.failNext('create_draft', upstreamUnavailable);
    await harness.pump(tester);
    expect(find.text('离线：仅保存在本机'), findsOneWidget);
    await tester.tap(find.text('重试保存'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(gateway.createDraftOperationIds.length, 2);
    expect(
      gateway.createDraftOperationIds.first,
      gateway.createDraftOperationIds.last,
    );
    expect(gateway.drafts, hasLength(1));
    expect(find.text('已保存到服务器'), findsOneWidget);
  });

  testWidgets(
    'publish retries with the same operation id after an unknown result',
    (WidgetTester tester) async {
      final FakeSpaceGateway gateway = FakeSpaceGateway();
      final ComposeHarness harness = ComposeHarness(gateway);
      await harness.pump(tester);
      await harness.type(tester, '发布重试');
      gateway.failNext('publish_draft', upstreamUnavailable);
      await tester.tap(find.byKey(SpaceComposePage.publishKey));
      await tester.pumpAndSettle();
      expect(harness.popped, isNull);
      expect(find.textContaining('无法连接服务器'), findsWidgets);
      await tester.tap(find.byKey(SpaceComposePage.publishKey));
      await tester.pumpAndSettle();
      expect(harness.popped, isNotNull);
      expect(gateway.publishOperationIds.length, 2);
      expect(
        gateway.publishOperationIds.first,
        gateway.publishOperationIds.last,
      );
    },
  );

  testWidgets('discard deletes the draft and its local buffer', (
    WidgetTester tester,
  ) async {
    final FakeSpaceGateway gateway = FakeSpaceGateway();
    final ComposeHarness harness = ComposeHarness(gateway);
    await harness.pump(tester);
    await harness.type(tester, '不要了');
    final String draftId = gateway.drafts.keys.single;
    await tester.tap(find.byKey(SpaceComposePage.discardKey));
    await tester.pumpAndSettle();
    await tester.tap(find.text('丢弃草稿'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('丢弃草稿'));
    await tester.pumpAndSettle();
    expect(gateway.drafts, isEmpty);
    expect(harness.store.draft(draftId), isNull);
    expect(harness.popped, isNull);
  });

  test('a tap during an in-flight autosave publishes the tapped text', () async {
    final _GateSpaceGateway gateway = _GateSpaceGateway();
    final SpaceOperation created = await gateway.createDraft(
      operationId: 'create',
      text: 'seed',
    );
    final String draftId = created.resourceId!;
    final SpaceComposeController controller = SpaceComposeController(
      gateway: gateway,
      store: SpaceLocalStore(scopeKey: gateway.scopeKey),
      draftId: draftId,
    );
    addTearDown(controller.dispose);
    await controller.start();

    controller.text.text = 'tapped content';
    final Completer<void> gate = gateway.updateGate = Completer<void>();
    final Future<void> save = controller.saveNow();
    await Future<void>.delayed(Duration.zero);
    expect(controller.phase, DraftSavePhase.saving);
    // The point of the change: a save in flight no longer disables the button.
    expect(controller.canPublish, isTrue);

    final Future<bool> publish = controller.publish();
    await Future<void>.delayed(Duration.zero);
    expect(controller.publishing, isTrue);

    gateway.updateGate = null;
    gate.complete();
    await save;
    expect(await publish, isTrue);

    final String? postId = controller.publishedPostId;
    expect(postId, isNotNull);
    expect(gateway.posts[postId]!.text, 'tapped content');
  });

  test('a second tap while publishing does not send again', () async {
    final FakeSpaceGateway gateway = FakeSpaceGateway();
    final SpaceOperation created = await gateway.createDraft(
      operationId: 'create',
      text: 'seed',
    );
    final String draftId = created.resourceId!;
    final SpaceComposeController controller = SpaceComposeController(
      gateway: gateway,
      store: SpaceLocalStore(scopeKey: gateway.scopeKey),
      draftId: draftId,
    );
    addTearDown(controller.dispose);
    await controller.start();
    controller.text.text = 'once';

    final Future<bool> first = controller.publish();
    final Future<bool> second = controller.publish();
    expect(await second, isFalse);
    expect(await first, isTrue);
    expect(gateway.publishOperationIds.length, 1);
  });
}

/// Holds one draft write open so a test can start a second operation on top.
class _GateSpaceGateway extends FakeSpaceGateway {
  Completer<void>? updateGate;

  @override
  Future<SpaceOperation> updateDraft({
    required String draftId,
    required String operationId,
    required int expectedVersion,
    required String text,
    String? referenceId,
    String? visibility,
    required List<String> imageIds,
  }) async {
    final Completer<void>? gate = updateGate;
    if (gate != null) {
      await gate.future;
    }
    return super.updateDraft(
      draftId: draftId,
      operationId: operationId,
      expectedVersion: expectedVersion,
      text: text,
      referenceId: referenceId,
      visibility: visibility,
      imageIds: imageIds,
    );
  }
}
