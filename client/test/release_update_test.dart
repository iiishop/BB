import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:bb_client/updates/release_policy.dart';
import 'package:bb_client/updates/release_update_controller.dart';
import 'package:bb_client/updates/update_contract.dart';

import 'support/release_test_support.dart';

const macosInfo = UpdatePlatformInfo(
  os: 'macos',
  architecture: 'arm64',
  version: '1.9.0',
  buildNumber: 5,
);

void main() {
  test('SemVer numeric, pre-release, build metadata and invalid forms', () {
    for (final pair in [
      ('1.9.0', '1.10.0'),
      ('1.0.0-rc.9', '1.0.0-rc.10'),
      ('1.0.0-alpha', '1.0.0'),
      ('0.0.1', '0.2.0'),
    ]) {
      expect(
        ReleaseVersion.parse(pair.$1).compareTo(ReleaseVersion.parse(pair.$2)),
        lessThan(0),
      );
    }
    expect(
      ReleaseVersion.parse('1.0.0+2')
          .compareTo(ReleaseVersion.parse('1.0.0+3')),
      0,
    );
    for (final invalid in [
      '01.0.0',
      '1.0',
      '1.0.0-01',
      '1.0.0-a..b',
      '1.0.0+',
    ]) {
      expect(() => ReleaseVersion.parse(invalid), throwsFormatException);
    }
  });
  test('highest stable version ignores order, draft, prerelease and older', () {
    final selected = selectRelease([
      release(version: '1.8.0'),
      release(),
      release(version: '2.0.0', draft: true),
      release(version: '2.0.0-rc.1'),
      release(version: '3.0.0', pre: true),
    ], info)!;
    expect(selected.version, '1.10.0');
    expect(selected.body, release()['body']);
    expect(
      selectRelease([
        release(version: '1.9.0'),
        release(version: '1.0.0'),
      ], info),
      isNull,
    );
    expect(
      selectRelease(
        [release(version: '0.0.1')],
        const UpdatePlatformInfo(
          os: 'windows',
          architecture: 'x64',
          version: '0.2.0',
          buildNumber: 1,
        ),
      ),
      isNull,
    );
  });
  test(
    'asset ambiguity, wrong architecture and foreign source fail closed',
    () {
      final row = release();
      final assets = row['assets'] as List;
      assets.add(Map<String, dynamic>.from(assets.first as Map));
      expect(() => selectRelease([row], info), throwsStateError);
      expect(
        () => selectRelease(
          [release()],
          const UpdatePlatformInfo(
            os: 'windows',
            architecture: 'arm64',
            version: '1.0.0',
            buildNumber: 1,
          ),
        ),
        throwsStateError,
      );
      final foreign = release();
      (foreign['assets'] as List).first['browser_download_url'] =
          'https://evil.example/package.zip';
      expect(() => selectRelease([foreign], info), throwsStateError);
      final missing = release();
      (missing['assets'] as List).removeLast();
      expect(() => selectRelease([missing], info), throwsStateError);
    },
  );
  test('checksums require unique exact filename and valid digest', () {
    expect(
      checksumFor(sums(), 'bb-1.10.0-windows-x64.zip'),
      sha256.convert(payload).toString(),
    );
    expect(
      () => checksumFor(sums() + sums(), 'bb-1.10.0-windows-x64.zip'),
      throwsFormatException,
    );
    expect(() => checksumFor(sums(), 'another.zip'), throwsFormatException);
    expect(() => checksumFor('bad checksum', 'a.zip'), throwsFormatException);
  });
  test('both macOS architectures require the same universal Release asset', () {
    final row = release(assetSuffix: 'macos.zip');
    for (final architecture in ['arm64', 'x64']) {
      final selected = selectRelease(
        [row],
        UpdatePlatformInfo(
          os: 'macos',
          architecture: architecture,
          version: '1.9.0',
          buildNumber: 5,
        ),
      );
      expect(selected?.asset.name, 'bb-1.10.0-macos.zip');
    }
    expect(() => selectRelease([release()], macosInfo), throwsStateError);
  });
  test(
    'gate blocks drafts and complete in-flight operation; admission is atomic',
    () async {
      final gate = InstallSafetyGate();
      final owner = Object();
      gate.setBlocker(owner, 'unsaved draft');
      expect(gate.acquire, throwsStateError);
      gate.setBlocker(owner, null);
      final pending = Completer<void>();
      final work = gate.protect(() => pending.future);
      expect(gate.acquire, throwsStateError);
      pending.complete();
      await work;
      gate.acquire();
      await expectLater(gate.protect(() async {}), throwsStateError);
      gate.release();
      await gate.protect(() async {});
    },
  );

  group('real HTTP transport + controller', () {
    late HttpServer server;
    late int port;
    late Directory temp;
    late ReleaseUpdateController controller;
    late Installer installer;
    late Map<String, dynamic> releaseRow;
    late String assetName;
    int checks = 0;
    int downloads = 0;
    int status = 200;
    String? retryAfter;
    bool wrongHash = false;
    bool truncated = false;
    bool foreignRedirect = false;
    bool hold = false;
    late Completer<void> downloadStarted;
    late Completer<void> finish;
    ReleaseUpdateController makeController() => ReleaseUpdateController(
      installer: installer,
      cacheDirectory: temp,
      safetyGate: InstallSafetyGate(),
      httpFactory: () => LoopbackClient(port),
    );
    setUp(() async {
      checks = 0;
      downloads = 0;
      releaseRow = release();
      assetName = 'bb-1.10.0-windows-x64.zip';
      status = 200;
      retryAfter = null;
      wrongHash = false;
      truncated = false;
      foreignRedirect = false;
      hold = false;
      downloadStarted = Completer<void>();
      finish = Completer<void>();
      temp = await Directory.systemTemp.createTemp('bb-update-test-');
      server = await HttpServer.bind('127.0.0.1', 0);
      port = server.port;
      server.listen((request) async {
        try {
          if (request.uri.path == '/repos/iiishop/BB/releases') {
            checks++;
            request.response.statusCode = status;
            if (retryAfter != null) {
              request.response.headers.set(
                HttpHeaders.retryAfterHeader,
                retryAfter!,
              );
            }
            request.response.write(jsonEncode([releaseRow]));
          } else if (request.uri.path.endsWith('/assets/8')) {
            request.response.write(sums(wrong: wrongHash, name: assetName));
          } else if (foreignRedirect) {
            request.response.statusCode = 302;
            request.response.headers.set(
              'location',
              'https://evil.example/package.zip',
            );
          } else {
            downloads++;
            if (!downloadStarted.isCompleted) downloadStarted.complete();
            request.response.add(truncated ? payload.sublist(0, 3) : payload);
            if (hold) {
              await request.response.flush();
              await finish.future;
            }
          }
          await request.response.close();
        } catch (_) {
          /* A cancelled socket is expected in the cancellation test. */
        }
      });
      installer = Installer();
      controller = makeController();
    });
    tearDown(() async {
      if (!finish.isCompleted) finish.complete();
      controller.dispose();
      await server.close(force: true);
      await temp.delete(recursive: true);
    });
    test(
      'macOS retries the checked ZIP and reports the restarted version current',
      () async {
        controller.dispose();
        installer = Installer(macosInfo);
        controller = makeController();
        releaseRow = release(assetSuffix: 'macos.zip');
        assetName = 'bb-1.10.0-macos.zip';
        await controller.checkOnce();
        expect(controller.snapshot.phase, UpdatePhase.available);
        expect(controller.snapshot.installedVersion, '1.9.0+5');
        expect(downloads, 0);
        truncated = true;
        await controller.download();
        expect(controller.snapshot.phase, UpdatePhase.failed);
        expect(await temp.list().isEmpty, isTrue);
        truncated = false;
        // A change in the listing must not replace this pending download.
        releaseRow = release(version: '2.0.0', assetSuffix: 'macos.zip');
        await controller.download();
        expect(controller.snapshot.phase, UpdatePhase.ready);
        expect(controller.snapshot.release?.asset.name, assetName);
        expect(checks, 1);
        expect(downloads, 2);
        expect(installer.installs, 0);

        controller.dispose();
        releaseRow = release(assetSuffix: 'macos.zip');
        installer = Installer(
          const UpdatePlatformInfo(
            os: 'macos',
            architecture: 'arm64',
            version: '1.10.0',
            buildNumber: 6,
          ),
        );
        controller = makeController();
        await controller.checkOnce();
        expect(controller.snapshot.phase, UpdatePhase.current);
        expect(controller.snapshot.installedVersion, '1.10.0+6');
        expect(downloads, 2);
      },
    );
    test(
      'one startup check, exact original body, manual retry after rate limit',
      () async {
        status = 429;
        await Future.wait([controller.checkOnce(), controller.checkOnce()]);
        expect(checks, 1);
        expect(controller.snapshot.phase, UpdatePhase.failed);
        status = 200;
        await controller.check();
        expect(checks, 2);
        expect(controller.snapshot.phase, UpdatePhase.available);
        expect(controller.snapshot.release!.body, release()['body']);
        expect(await temp.list().isEmpty, isTrue); // Check never downloads.
      },
    );
    test('manual retries wait until the advertised HTTP date', () async {
      status = 429;
      retryAfter = HttpDate.format(
        DateTime.now().add(const Duration(minutes: 2)),
      );
      await controller.checkOnce();
      expect(controller.snapshot.phase, UpdatePhase.failed);
      expect(controller.snapshot.message, contains('请求受限'));
      status = 200;
      await controller.check();
      expect(checks, 1);
    });
    test('download verifies, draft blocks install, explicit retry invokes installer', () async {
      await controller.check();
      await controller.download();
      expect(controller.snapshot.phase, UpdatePhase.ready);
      controller.safetyGate.setBlocker('draft', 'Finish draft');
      await controller.install();
      expect(installer.installs, 0);
      controller.safetyGate.setBlocker('draft', null);
      await controller.install();
      expect(installer.installs, 1);
      expect(controller.snapshot.phase, UpdatePhase.installerOpened);
      expect(controller.safetyGate.installing, isTrue);
      await expectLater(
        controller.safetyGate.protect(() async {}),
        throwsStateError,
      );
      controller.finishPlatformInstall(installed: false);
      expect(controller.safetyGate.installing, isFalse);
      expect(controller.snapshot.phase, UpdatePhase.failed);
    });
    test(
      'wrong hash, truncated body and foreign redirect never reach installer',
      () async {
        await controller.check();
        wrongHash = true;
        await controller.download();
        expect(controller.snapshot.phase, UpdatePhase.failed);
        expect(await temp.list().isEmpty, isTrue);
        wrongHash = false;
        truncated = true;
        await controller.download();
        expect(controller.snapshot.phase, UpdatePhase.failed);
        truncated = false;
        foreignRedirect = true;
        await controller.download();
        expect(controller.snapshot.phase, UpdatePhase.failed);
        await controller.install();
        expect(installer.installs, 0);
        foreignRedirect = false;
        await controller.download();
        expect(controller.snapshot.phase, UpdatePhase.ready);
      },
    );
    test(
      'cancel and immediate retry cannot race old staging cleanup',
      () async {
        await controller.check();
        hold = true;
        final download = controller.download();
        await downloadStarted.future;
        controller.cancel();
        await controller.download(); // Still busy; must be ignored.
        finish.complete();
        await download;
        expect(controller.snapshot.phase, UpdatePhase.cancelled);
        expect(await temp.list().isEmpty, isTrue);
        hold = false;
        await controller.download();
        expect(controller.snapshot.phase, UpdatePhase.ready);
      },
    );
    test(
      'tampering after verification is rejected at installation boundary',
      () async {
        await controller.check();
        await controller.download();
        final file = await temp
            .list(recursive: true)
            .where((e) => e is File)
            .cast<File>()
            .first;
        await file.writeAsString('tampered');
        await controller.install();
        expect(installer.installs, 0);
        expect(controller.snapshot.phase, UpdatePhase.failed);
      },
    );
    test(
      'offline check is visible and does not throw out of startup',
      () async {
        await server.close(force: true);
        await controller.checkOnce();
        expect(controller.snapshot.phase, UpdatePhase.failed);
        expect(controller.snapshot.message, contains('网络'));
      },
    );
  });
}
