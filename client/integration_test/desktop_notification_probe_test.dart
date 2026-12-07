import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dbus/dbus.dart';
import 'package:flutter_local_notifications_linux/flutter_local_notifications_linux.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fvp/mdk.dart' as mdk;
import 'package:integration_test/integration_test.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:window_manager/window_manager.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('desktop notification integration follows the headless guard', (
    tester,
  ) async {
    await tester.runAsync(() async {
      // Only the explicit probe invocation claims D-Bus fixture names.
      final probeRequested =
          Platform.environment['BB_RUN_DESKTOP_NOTIFICATION_PROBE'] == '1';
      final disabled =
          Platform.environment['BB_DISABLE_DESKTOP_INTEGRATION'] == '1';
      if (Platform.isLinux && probeRequested && !disabled) {
        await _exerciseDesktop();
      } else {
        expect(await _closeIsIntercepted(), isFalse);
      }
    });
  });
}

Future<bool> _closeIsIntercepted() async {
  await windowManager.ensureInitialized();
  return windowManager.isPreventClose();
}

Future<void> _exerciseDesktop() async {
  await windowManager.ensureInitialized();
  final previous = await windowManager.isPreventClose();
  await trayManager.setIcon('assets/profile/default-cover.png');
  try {
    await trayManager.setContextMenu(Menu(items: [MenuItem(label: 'Exit')]));
    await windowManager.setPreventClose(true);
    expect(await windowManager.isPreventClose(), isTrue);
    await _exerciseNotifications();
    await _exerciseLoop();
  } finally {
    await windowManager.setPreventClose(previous);
    await trayManager.destroy();
  }
  expect(await windowManager.isPreventClose(), previous);
}

Future<void> _exerciseNotifications() async {
  final bus = DBusClient.session();
  final fixture = _NotificationFixture();
  try {
    expect(
      await bus.requestName(
        fixture.interface,
        flags: {DBusRequestNameFlag.doNotQueue},
      ),
      DBusRequestNameReply.primaryOwner,
    );
    await bus.registerObject(fixture);

    final received = Completer<String?>();
    final notifications = LinuxFlutterLocalNotificationsPlugin();
    expect(
      await notifications.initialize(
        settings: const LinuxInitializationSettings(defaultActionName: 'Open'),
        onDidReceiveNotificationResponse: (response) =>
            received.complete(response.payload),
      ),
      isTrue,
    );
    expect((await notifications.getCapabilities()).actions, isTrue);
    await notifications.show(id: 670, title: 'BB', payload: 'probe-open');
    expect(
      (await notifications.getSystemIdMap())[670],
      _NotificationFixture.id,
    );
    await fixture.activate();
    expect(
      await received.future.timeout(const Duration(seconds: 5)),
      'probe-open',
    );
    await notifications.cancel(id: 670);
    expect(fixture.closed, _NotificationFixture.id);
  } finally {
    await bus.close();
  }
}

class _NotificationFixture extends DBusObject {
  _NotificationFixture()
    : super(DBusObjectPath('/org/freedesktop/Notifications'));

  static const id = 6700;
  final interface = 'org.freedesktop.Notifications';
  int? closed;

  Future<void> activate() => emitSignal(interface, 'ActionInvoked', [
    DBusUint32(id),
    const DBusString('default'),
  ]);

  @override
  Future<DBusMethodResponse> handleMethodCall(DBusMethodCall call) async {
    if (call.interface != interface) return super.handleMethodCall(call);
    switch (call.name) {
      case 'GetCapabilities':
        return DBusMethodSuccessResponse([
          DBusArray.string(['actions']),
        ]);
      case 'Notify':
        expect(call.values[3], const DBusString('BB'));
        expect(
          (call.values[5] as DBusArray).children,
          contains(const DBusString('default')),
        );
        return DBusMethodSuccessResponse([DBusUint32(id)]);
      case 'CloseNotification':
        closed = (call.values.single as DBusUint32).value;
        return DBusMethodSuccessResponse();
      default:
        return super.handleMethodCall(call);
    }
  }
}

Future<void> _exerciseLoop() async {
  final directory = await Directory.systemTemp.createTemp('bb-probe-audio-');
  final sound = File('${directory.path}/silence.wav');
  // A short silent PCM clip exercises playback without audible output.
  const sampleRate = 48000;
  const samples = sampleRate ~/ 2;
  final wave = ByteData(44 + 2 * samples)
    ..setUint32(0, 0x52494646)
    ..setUint32(4, 36 + 2 * samples, Endian.little)
    ..setUint32(8, 0x57415645)
    ..setUint32(12, 0x666d7420)
    ..setUint32(16, 16, Endian.little)
    ..setUint16(20, 1, Endian.little)
    ..setUint16(22, 1, Endian.little)
    ..setUint32(24, sampleRate, Endian.little)
    ..setUint32(28, 2 * sampleRate, Endian.little)
    ..setUint16(32, 2, Endian.little)
    ..setUint16(34, 16, Endian.little)
    ..setUint32(36, 0x64617461)
    ..setUint32(40, 2 * samples, Endian.little);
  final player = mdk.Player();
  try {
    await sound.writeAsBytes(wave.buffer.asUint8List());
    player
      ..setProperty('audio.renderer', 'ALSA')
      ..media = sound.path
      ..volume = 0
      ..loop = -1;
    expect(
      await player.prepare().timeout(const Duration(seconds: 5)),
      greaterThanOrEqualTo(0),
    );
    player.state = mdk.PlaybackState.playing;
    final time = Stopwatch()..start();
    var previous = 0;
    var wraps = 0;
    while (time.elapsed < const Duration(seconds: 5) && wraps < 2) {
      await Future<void>.delayed(const Duration(milliseconds: 25));
      final position = player.position;
      if (previous - position > 200) wraps++;
      previous = position;
    }
    expect(wraps, 2);
    player.state = mdk.PlaybackState.stopped;
    expect(player.waitFor(mdk.PlaybackState.stopped, timeout: 1000), isTrue);
  } finally {
    await player.disposeAsync();
    await directory.delete(recursive: true);
  }
}
