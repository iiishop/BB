import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:bb_client/app.dart';
import 'package:bb_client/main.dart';
import 'package:bb_client/models/chat_models.dart';
import 'package:bb_client/services/auth_service.dart';
import 'package:bb_client/services/chat_ledger.dart';
import 'package:bb_client/services/private_cache_scope.dart';
import 'package:bb_client/services/profile_service.dart';
import 'package:bb_client/services/server_address_store.dart';
import 'package:bb_client/services/session_store.dart';
import 'package:bb_client/ui/home_view.dart';
import 'package:bb_client/ui/server_settings_scope.dart';
import 'package:bb_client/ui/server_setup_page.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_auth_backend.dart';

class _LoopbackHttp extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)..idleTimeout = Duration.zero;
}

Future<File> _write(Uri root, String relative) async {
  final file = File.fromUri(root.resolve(relative));
  await file.parent.create(recursive: true);
  return file.writeAsString(relative);
}

// The real file/HTTP operations and the widget's pending microtasks must
// both advance while the production service queues drain.
Future<T?> _drive<T>(
  WidgetTester tester,
  String step,
  Future<T> Function() action,
) async {
  var finished = false;
  T? value;
  Object? failure;
  StackTrace? stack;
  await tester.runAsync(() async {
    unawaited(
      action().then<void>(
        (result) {
          value = result;
          finished = true;
        },
        onError: (Object error, StackTrace trace) {
          failure = error;
          stack = trace;
          finished = true;
        },
      ),
    );
  });
  for (var attempt = 0; !finished && attempt < 200; attempt++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 15)),
    );
    await tester.pump();
  }
  expect(finished, isTrue, reason: step);
  if (failure != null) Error.throwWithStackTrace(failure!, stack!);
  return value;
}

const _pendingSend = ChatOperationRecord(
  operationId: 'pending-send',
  kind: 'send_message',
  targetAccount: '10000002',
  state: 'unknown',
  sourceDigest: 'retained',
  parts: [],
);

void main() {
  for (final transition in ['logout', 'account change', 'server switch']) {
    testWidgets('production private cache cleanup guard for $transition', (
      tester,
    ) async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final backend = await tester.runAsync(FakeAuthBackend.start);
        final nextBackend = await tester.runAsync(FakeAuthBackend.start);
        final root = (await tester.runAsync(
          () => Directory.systemTemp.createTemp('bb-cache-lifecycle-'),
        ))!;
        addTearDown(() async {
          await backend!.close();
          await nextBackend!.close();
          await root.delete(recursive: true);
        });
        final account = backend!.validAccount;
        final session = SessionStore.atPath('${root.path}/session.json');
        final address = ServerAddressStore.atPath('${root.path}/server.json');
        await _drive(tester, 'seed legacy credential and ledger', () async {
          await address.write(backend.baseUri);
          await session.write(
            PersistedSession(
              account: account,
              username: backend.username,
              token: backend.issuedToken,
            ),
          );
          // Seed a pre-partition ledger to exercise migration through BbRoot.
          await ChatLedger.atPath('${root.path}/chat-ledger.json')
              .saveOperation(account, _pendingSend);
        });
        await tester.pumpWidget(
          BbRoot(sessionFile: session.file, addressStore: address),
        );
        final appFinder = find.byType(BbClientApp);
        AuthService? auth;
        for (var attempt = 0; attempt < 100; attempt++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 15)),
          );
          await tester.pump();
          if (appFinder.evaluate().isNotEmpty) {
            auth =
                tester.widget<BbClientApp>(appFinder).authGateway
                    as AuthService;
            if (auth.session.identity?.account == account) break;
          }
        }
        expect(auth?.session.identity?.account, account);
        final app = tester.widget<BbClientApp>(appFinder);
        final chat = app.chat!;
        final cacheScope = PrivateCacheScope.of(backend.baseUri, account)!;
        final avatars = (app.profile! as ProfileService).cache;
        final groups = app.groups!.avatarCache;
        final media = chat.mediaDisk!;
        final chatRoot = chat.downloads.cacheRoot;
        final scopedChat = cacheScope.directory(chatRoot);
        final dropped = <File>[];
        final retained = <File>[];

        await _drive(tester, 'seed all production caches', () async {
          final bytes = Uint8List.fromList([1, 2, 3]);
          await avatars.write('10000002', bytes, 'user-v1');
          await groups.write('group-10000002', bytes, 'group-v1');
          await media.write(cacheScope.key('space-original', 'image-1'), bytes);
          for (final name in [
            'avatar-cache',
            'group-avatar-cache',
            'space-media',
          ]) {
            final partition = cacheScope.directory(
              Directory.fromUri(root.uri.resolve('$name/')),
            );
            final cached = await partition
                .list()
                .where((entry) => entry is File)
                .cast<File>()
                .toList();
            expect(
              cached,
              isNotEmpty,
              reason: 'the production $name must be registered',
            );
            dropped.addAll(cached);
          }
          dropped.addAll([
            await _write(root.uri, 'avatar-cache/10000002.png'),
            await _write(root.uri, 'avatar-cache/10000002.version'),
            await _write(root.uri, 'group-avatar-cache/group-10000002.png'),
            await _write(root.uri, 'space-media/original_image-1.bin'),
            await _write(root.uri, 'chat-cache/images/legacy.png'),
            await _write(scopedChat.uri, 'images/private.png'),
            await _write(root.uri, 'chat-ledger.json.v2.bak'),
            await _write(root.uri, 'chat-ledger.json.v2.bak.tmp'),
            await _write(
              root.uri,
              'chat-ledgers/${cachePathToken(backend.baseUri.toString())}.json.v2.bak',
            ),
          ]);
          final reservation = await _write(
            scopedChat.uri,
            'images/pending.png',
          );
          retained.addAll([
            reservation,
            await _write(chatRoot.uri, '.staging/dl-pending.part'),
            await _write(chatRoot.uri, '.terminal/dl-pending.json'),
            await _write(root.uri, 'Downloads/chosen.png'),
            await _write(root.uri, 'space-downloads-123.json'),
          ]);
          await chat.ledger.saveDownload(
            account,
            DownloadTask(
              taskId: 'dl-pending',
              operationId: 'pending-download',
              consumerSession: 'human:$account',
              status: DownloadStatus.pending,
              plannedPath: reservation.path,
              privateCache: true,
            ),
          );
        });

        if (transition == 'server switch') {
          ServerSettingsScope.maybeOf(tester.element(appFinder))!();
          await tester.pump();
          final setup = tester.widget<ServerSetupPage>(
            find.byType(ServerSetupPage),
          );
          await _drive(
            tester,
            'switch server',
            () => setup.onSubmit(nextBackend!.baseUri),
          );
          await tester.pump();
        } else if (transition == 'account change') {
          final oldView = tester.widget<HomeView>(find.byType(HomeView));
          backend.validAccount = '10000002';
          backend.issuedToken = 'replacement-token';
          await _drive(
            tester,
            'replace account',
            () => auth!.login(
              account: backend.validAccount,
              password: backend.validPassword,
            ),
          );
          oldView.onSessionExpired();
          await tester.pump();
          expect(auth!.session.identity?.account, '10000002');
        } else {
          final result = await _drive(tester, 'logout', auth!.logout);
          expect(result?.serverNotified, isFalse);
          expect(result?.warning, isNull);
        }

        await _drive(tester, 'verify disk and retained ledger', () async {
          if (transition == 'account change') {
            expect((await session.read())?.account, '10000002');
          }
          for (final file in dropped) {
            expect(await file.exists(), isFalse, reason: file.path);
          }
          for (final file in retained) {
            expect(await file.exists(), isTrue, reason: file.path);
          }
          final restored = await ChatLedger.forServer(
            File.fromUri(root.uri.resolve('chat-ledger.json')),
            backend.baseUri,
            claimLegacy: false,
          );
          expect(
            (await restored.operation(
              account,
              _pendingSend.operationId,
            ))?.state,
            'unknown',
          );
          expect(
            (await restored.download(account, 'dl-pending'))?.status,
            DownloadStatus.pending,
          );
          final other = await ChatLedger.forServer(
            File.fromUri(root.uri.resolve('chat-ledger.json')),
            nextBackend!.baseUri,
            claimLegacy: false,
          );
          expect(
            await other.operation(account, _pendingSend.operationId),
            isNull,
          );
        });
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 16));
      }, _LoopbackHttp());
    });
  }

  for (final explicitSave in [false, true]) {
    testWidgets(
      'upgraded download survives server round trip (saved=$explicitSave)',
      (tester) async {
        await HttpOverrides.runWithHttpOverrides(() async {
          final a = (await tester.runAsync(FakeAuthBackend.start))!;
          final b = (await tester.runAsync(FakeAuthBackend.start))!;
          final root = (await tester.runAsync(
            () => Directory.systemTemp.createTemp('bb-legacy-'),
          ))!;
          addTearDown(() async {
            await a.close();
            await b.close();
            await root.delete(recursive: true);
          });
          final session = SessionStore.atPath('${root.path}/session.json');
          final addresses = ServerAddressStore.atPath(
            '${root.path}/server.json',
          );
          final file = File.fromUri(
            root.uri.resolve('chat-cache/images/user.png'),
          );
          final legacy = File.fromUri(root.uri.resolve('chat-ledger.json'));
          final status = explicitSave
              ? DownloadStatus.succeeded
              : DownloadStatus.pending;
          await _drive(tester, 'seed pre-upgrade files', () async {
            await addresses.write(a.baseUri);
            await session.write(
              PersistedSession(
                account: a.validAccount,
                username: a.username,
                token: a.issuedToken,
              ),
            );
            await file.parent.create(recursive: true);
            await file.writeAsBytes(explicitSave ? [1, 2, 3] : []);
            final ledger = ChatLedger.atPath(legacy.path);
            final operation = explicitSave ? 'save_old' : 'download_old';
            await ledger.saveDownload(
              a.validAccount,
              DownloadTask(
                taskId: 'dl-123-1',
                operationId: operation,
                consumerSession: 'human:${a.validAccount}',
                status: status,
                plannedPath: file.path,
                actualPath: explicitSave ? file.path : null,
                mediaId: 'media-1',
                filename: 'user.png',
              ),
            );
            await ledger.saveDownloadOperation(
              a.validAccount,
              operation,
              'dl-123-1',
            );
          });
          await tester.pumpWidget(
            BbRoot(sessionFile: session.file, addressStore: addresses),
          );
          final app = find.byType(BbClientApp);
          for (int i = 0; i < 100; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 15)),
            );
            await tester.pump();
            if (app.evaluate().isNotEmpty &&
                (tester.widget<BbClientApp>(app).authGateway as AuthService)
                        .session
                        .identity
                        ?.account ==
                    a.validAccount) {
              break;
            }
          }
          expect(
            (tester.widget<BbClientApp>(app).authGateway as AuthService)
                .session
                .identity
                ?.account,
            a.validAccount,
          );
          Future<void> switchTo(Uri address) async {
            ServerSettingsScope.maybeOf(tester.element(app))!();
            await tester.pump();
            final setup = tester.widget<ServerSetupPage>(
              find.byType(ServerSetupPage),
            );
            await _drive(tester, 'switch', () => setup.onSubmit(address));
            await tester.pump();
          }

          final firstOrphan = (await _drive(
            tester,
            'write legacy cache on A',
            () => _write(root.uri, 'chat-cache/images/orphan-a.png'),
          ))!;
          await switchTo(b.baseUri);
          await _drive(tester, 'after A -> B', () async {
            expect(await file.exists(), isTrue);
            expect(await firstOrphan.exists(), isFalse);
          });
          final secondOrphan = (await _drive(
            tester,
            'write legacy cache on B',
            () => _write(root.uri, 'chat-cache/images/orphan-b.png'),
          ))!;
          await switchTo(a.baseUri);
          await _drive(tester, 'after B -> A', () async {
            final ledger = await ChatLedger.forServer(
              legacy,
              a.baseUri,
              claimLegacy: false,
            );
            expect(
              (await ledger.download(a.validAccount, 'dl-123-1'))?.status,
              status,
            );
            expect(
              await file.exists(),
              isTrue,
              reason: 'Server A ledger still owns file after B cleanup',
            );
            expect(await file.readAsBytes(), explicitSave ? [1, 2, 3] : []);
            expect(await secondOrphan.exists(), isFalse);
          });
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(seconds: 16));
        }, _LoopbackHttp());
      },
    );
  }
}
