import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('bb/notification_probe');

  testWidgets('specialUse service starts, replaces and stops by generation', (
    tester,
  ) async {
    await tester.runAsync(() async {
      Future<bool?> change(String method, int generation) =>
          channel.invokeMethod<bool>(method, {'authGeneration': generation});

      Future<Map<String, Object?>> waitFor(int? generation) async {
        final deadline = Stopwatch()..start();
        while (deadline.elapsed < const Duration(seconds: 5)) {
          final status = (await channel.invokeMapMethod<String, Object?>(
            'status',
          ))!;
          if (status['generation'] == generation) return status;
          await Future<void>.delayed(const Duration(milliseconds: 25));
        }
        throw StateError(
          'Foreground service did not reach generation ${generation ?? "stopped"}',
        );
      }

      expect(await change('start', 1), isTrue);
      final running = await waitFor(1);
      expect(running['sdk'], isIn([34, 35, 36]));
      expect(running['isSpecialUse'], isTrue);
      expect(running['importance'], 2);
      // Run on a clean install. Existing channels belong to the user.
      expect(running['silent'], isTrue);
      expect(await change('start', 1), isTrue);
      expect(await change('start', 2), isTrue);
      expect((await waitFor(2))['isSpecialUse'], isTrue);
      expect(await change('stop', 1), isFalse);
      expect((await waitFor(2))['isSpecialUse'], isTrue);
      expect(await change('stop', 2), isTrue);
      expect((await waitFor(null))['isSpecialUse'], isFalse);
      expect(await change('start', 2), isFalse);

      final fullScreen = await channel.invokeMethod<bool>('canUseFullScreen');
      const expected = String.fromEnvironment('BB_PROBE_FULL_SCREEN');
      expect(fullScreen, isNotNull);
      if (expected.isNotEmpty) expect(fullScreen, expected == 'granted');
    });
  });
}
