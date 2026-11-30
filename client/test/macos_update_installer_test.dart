import 'dart:io';

import 'package:bb_client/updates/macos_update_installer.dart';
import 'package:bb_client/updates/release_policy.dart';
import 'package:bb_client/updates/update_contract.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/release_test_support.dart';

class ExitRequested implements Exception {
  const ExitRequested(this.code);
  final int code;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('bb/macos_update');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final adapter = MacosUpdateInstaller(
    quit: (code) => throw ExitRequested(code),
  );
  const installed = UpdatePlatformInfo(
    os: 'macos',
    version: '1.9.0',
    architecture: 'x64',
    buildNumber: 5,
  );

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test(
    'reads the actual version, build and architecture from the bundle',
    () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.method, 'platformInfo');
        return {
          'version': installed.version,
          'architecture': installed.architecture,
          'buildNumber': installed.buildNumber,
        };
      });
      final result = await adapter.platformInfo();
      expect(result.os, installed.os);
      expect(result.version, installed.version);
      expect(result.architecture, installed.architecture);
      expect(result.buildNumber, installed.buildNumber);
    },
  );

  test(
    'passes the verified ZIP and only quits after replacement succeeds',
    () async {
      final target = selectRelease([
        release(assetSuffix: 'macos.zip'),
      ], installed)!;
      final archive = File(target.asset.name);
      final update = VerifiedUpdate(
        release: target,
        file: archive,
        sha256: 'a' * 64,
      );
      var confirmed = false;
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.method, 'install');
        expect(call.arguments, {
          'archive': archive.absolute.path,
          'size': target.asset.size,
          'sha256': update.sha256,
          'version': target.version,
        });
        if (!confirmed) {
          throw PlatformException(code: 'macos_update', message: '已取消安装');
        }
        return true;
      });
      await expectLater(
        adapter.install(update),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            '已取消安装',
          ),
        ),
      );
      confirmed = true;
      await expectLater(
        adapter.install(update),
        throwsA(isA<ExitRequested>().having((error) => error.code, 'code', 0)),
      );
    },
  );
}
