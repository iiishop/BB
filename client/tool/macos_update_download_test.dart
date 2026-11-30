import 'dart:convert';
import 'dart:io';

import 'package:bb_client/updates/macos_update_installer.dart';
import 'package:bb_client/updates/release_update_controller.dart';
import 'package:bb_client/updates/update_contract.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../test/support/release_test_support.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('the native install entry accepts the ZIP staged by the downloader', () async {
    final previousOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = previousOverrides);
    final environment = Platform.environment;
    final fixture = environment['BB_MACOS_UPDATE_FIXTURE']!;
    final cacheBase = environment['BB_MACOS_UPDATE_CACHE_BASE']!;
    final version = environment['BB_MACOS_UPDATE_VERSION']!;
    final zip = File(environment['BB_MACOS_UPDATE_ZIP']!);
    final size = await zip.length();
    final digest = await sha256.bind(zip.openRead()).first;
    final asset = 'bb-$version-macos.zip';
    final checksums = '$digest  $asset\n';
    final row = release(version: version, assetSuffix: 'macos.zip', size: size);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      final response = request.response;
      try {
        switch (request.uri.path) {
          case '/repos/iiishop/BB/releases':
            response.write(jsonEncode([row]));
          case '/repos/iiishop/BB/releases/assets/7':
            response.contentLength = size;
            await response.addStream(zip.openRead());
          case '/repos/iiishop/BB/releases/assets/8':
            response.write(checksums);
          default:
            response.statusCode = HttpStatus.notFound;
        }
        await response.close();
      } on IOException {
        // The range probe may close the response after seeing that it is a 200.
      }
    });

    Future<ProcessResult> validate(Map<String, Object?> args) =>
        Process.run(fixture, ['--validate-stage', cacheBase, jsonEncode(args)]);

    const channel = MethodChannel('bb/macos_update');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    const afterValidation = 'fixture stopped before the folder picker';
    messenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'cacheDirectory':
          final result = await Process.run(fixture, ['--cache', cacheBase]);
          expect(result.exitCode, 0, reason: result.stderr.toString());
          return result.stdout.toString().trim();
        case 'platformInfo':
          return {
            'architecture': 'arm64',
            'version': '0.0.0',
            'buildNumber': 1,
          };
        case 'install':
          final args = Map<String, Object?>.from(call.arguments as Map);
          final downloaded = File(args['archive']! as String);
          expect(await downloaded.length(), size);
          final accepted = await validate(args);
          expect(accepted.exitCode, 0, reason: accepted.stderr.toString());

          final outside = Directory('$cacheBase/update-outside');
          await outside.create();
          final foreign = await File('${outside.path}/$asset').create();
          final link = await Link('${downloaded.parent.path}/escape')
              .create(outside.path);
          for (final path in [foreign.path, '${link.path}/$asset']) {
            final rejected = await validate({...args, 'archive': path});
            expect(rejected.exitCode, 1);
            expect(rejected.stderr, contains('不在 BB 的下载暂存目录'));
          }
          throw PlatformException(code: 'fixture', message: afterValidation);
        default:
          fail('Unexpected macOS update call: ${call.method}');
      }
    });

    const installer = MacosUpdateInstaller();
    final cache = await installer.cacheDirectory();
    final base = await Directory(cacheBase).create(recursive: true);
    final canonicalBase = await base.resolveSymbolicLinks();
    expect(cache.path, '$canonicalBase/ai.bb.bbClient/dea479-updates');
    final controller = ReleaseUpdateController(
      installer: installer,
      cacheDirectory: cache,
      safetyGate: InstallSafetyGate(),
      httpFactory: () => LoopbackClient(server.port),
    );
    addTearDown(controller.dispose);
    await controller.check();
    expect(
      controller.snapshot.phase,
      UpdatePhase.available,
      reason: controller.snapshot.message,
    );
    await controller.download();
    expect(
      controller.snapshot.phase,
      UpdatePhase.ready,
      reason: controller.snapshot.message,
    );
    await controller.install();
    expect(controller.snapshot.message, afterValidation);
  });
}
