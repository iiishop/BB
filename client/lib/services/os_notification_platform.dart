import 'dart:async';
import 'dart:io';
import 'dart:ui' show AppExitResponse;

import 'package:dbus/dbus.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_local_notifications_linux/flutter_local_notifications_linux.dart';
import 'package:fvp/mdk.dart' as mdk;
import 'package:path_provider/path_provider.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:window_manager/window_manager.dart';

import '../models/os_notification.dart';
import 'notification_event_bus.dart';

class OsNotificationPlatform
    with TrayListener, WindowListener
    implements PlatformNotificationSink {
  OsNotificationPlatform({required this.prepareExit});

  final Future<void> Function() prepareExit;
  static const _channel = MethodChannel('bb/os_notifications');
  final _activations = StreamController<String>.broadcast();
  @override
  Stream<String> get activations => _activations.stream;

  final isViewing = ValueNotifier(false);
  final _linuxIds = <String, int>{};
  LinuxFlutterLocalNotificationsPlugin? _linux;
  AppLifecycleListener? _lifecycle;
  DBusClient? _trayBus;
  StreamSubscription<DBusSignal>? _trayOwnerChanges;
  mdk.Player? _player;
  File? _ringFile;
  String? _ringing;
  bool _exiting = false;
  bool _tray = false;
  bool _desktopWindow = false;
  bool _foreground = false;
  bool _windowFocused = false;
  bool _windowVisible = false;
  int _sequence = 0;
  String? _initialActivation;
  bool _activationReady = false;

  static bool get desktop =>
      Platform.isLinux || Platform.isMacOS || Platform.isWindows;
  static bool get desktopDisabled =>
      Platform.environment['BB_DISABLE_DESKTOP_INTEGRATION'] == '1' ||
      Platform.environment.containsKey('FLUTTER_TEST');

  void closeActivations() {
    _activationReady = false;
  }

  String? get pendingInitialActivation => _initialActivation;

  String? takeInitialActivation() {
    _activationReady = true;
    final id = _initialActivation;
    _initialActivation = null;
    return id;
  }

  Future<void> initialize() async {
    if ((!desktop && !Platform.isAndroid) || (desktop && desktopDisabled)) {
      return;
    }
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'activate' && call.arguments is String) {
        final id = call.arguments as String;
        if (_activationReady && _activations.hasListener) {
          _activations.add(id);
        } else {
          _initialActivation = id;
        }
      }
    });
    _foreground =
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
    _lifecycle = AppLifecycleListener(
      onExitRequested: desktop
          ? () async {
              try {
                await _prepareExit();
              } on Exception {
                // An unavailable window or tray cannot keep the app open.
              }
              return AppExitResponse.exit;
            }
          : null,
      onStateChange: (state) {
        _foreground = state == AppLifecycleState.resumed;
        _syncViewing();
      },
    );
    _initialActivation ??= await _invoke<String>('activatePending');
    if (!desktop) return;
    try {
      await windowManager.ensureInitialized();
      windowManager.addListener(this);
      _desktopWindow = true;
      _windowFocused = await windowManager.isFocused();
      _windowVisible = await windowManager.isVisible();
      _syncViewing();
      if (Platform.isLinux) {
        _trayBus = DBusClient.session();
        _trayOwnerChanges =
            DBusSignalStream(
              _trayBus!,
              sender: 'org.freedesktop.DBus',
              interface: 'org.freedesktop.DBus',
              name: 'NameOwnerChanged',
            ).listen((signal) {
              if (signal.values.first ==
                  const DBusString('org.kde.StatusNotifierWatcher')) {
                unawaited(_updateTray());
              }
            }, onError: (Object _) {});
      }
      await _updateTray();
    } on Exception {
      if (_desktopWindow) await windowManager.setPreventClose(false);
    }
  }

  Future<void> _updateTray() async {
    if (_exiting) return;
    try {
      final available = !Platform.isLinux || await _linuxTrayAvailable();
      if (_exiting) return;
      if (!available) {
        if (!_tray) return;
        _tray = false;
        await windowManager.setPreventClose(false);
        await trayManager.destroy();
        trayManager.removeListener(this);
        if (!await windowManager.isVisible()) await _openWindow();
        return;
      }
      if (_tray) return;
      await trayManager.setIcon(
        Platform.isWindows
            ? 'windows/runner/resources/app_icon.ico'
            : 'assets/icon.png',
      );
      await trayManager.setContextMenu(
        Menu(
          items: [
            MenuItem(key: 'open', label: '打开主窗口'),
            MenuItem.separator(),
            MenuItem(key: 'exit', label: '彻底退出'),
          ],
        ),
      );
      if (_exiting) {
        await trayManager.destroy();
        return;
      }
      trayManager.addListener(this);
      await windowManager.setPreventClose(true);
      _tray = true;
    } on Exception {
      _tray = false;
      await windowManager.setPreventClose(false);
      await trayManager.destroy();
    }
  }

  Future<bool> _linuxTrayAvailable() async {
    try {
      final watcher = DBusRemoteObject(
        _trayBus!,
        name: 'org.kde.StatusNotifierWatcher',
        path: DBusObjectPath('/StatusNotifierWatcher'),
      );
      return await watcher.getProperty(
            'org.kde.StatusNotifierWatcher',
            'IsStatusNotifierHostRegistered',
          ) ==
          const DBusBoolean(true);
    } on Exception {
      return false;
    }
  }

  void _syncViewing() {
    isViewing.value =
        _foreground && (!desktop || (_windowVisible && _windowFocused));
  }

  @override
  void onWindowFocus() {
    _windowFocused = true;
    _windowVisible = true;
    _syncViewing();
  }

  @override
  void onWindowBlur() {
    _windowFocused = false;
    _syncViewing();
  }

  @override
  void onWindowMinimize() {
    _windowVisible = false;
    _syncViewing();
  }

  @override
  void onWindowClose() {
    if (_tray && !_exiting) {
      _windowVisible = false;
      _syncViewing();
      unawaited(windowManager.hide());
    }
  }

  @override
  void onTrayIconMouseDown() => unawaited(_openWindow());

  @override
  void onTrayIconRightMouseDown() => unawaited(trayManager.popUpContextMenu());

  @override
  void onTrayMenuItemClick(MenuItem menuItem) {
    if (menuItem.key == 'open') unawaited(_openWindow());
    if (menuItem.key == 'exit') unawaited(_exit());
  }

  Future<void> _openWindow() async {
    if (!_desktopWindow) return;
    await windowManager.show();
    await windowManager.focus();
    _windowVisible = true;
    _syncViewing();
  }

  Future<void> reveal() async {
    if (!desktop || desktopDisabled) return;
    await _openWindow();
    await _invoke<void>('reveal');
  }

  Future<void> _exit() async {
    await _prepareExit();
    await windowManager.close();
  }

  Future<void> _prepareExit() async {
    if (_exiting) return;
    _exiting = true;
    try {
      if (_desktopWindow) await windowManager.setPreventClose(false);
      await prepareExit();
    } finally {
      await _stopRing();
      if (_tray) await trayManager.destroy();
      trayManager.removeListener(this);
      windowManager.removeListener(this);
      await _trayOwnerChanges?.cancel();
      await _trayBus?.close();
      _lifecycle?.dispose();
    }
  }

  @override
  Future<void> show(PresentedNotification notification) async {
    if (desktop && desktopDisabled) return;
    if (Platform.isLinux) {
      await _showLinux(notification);
    } else {
      // macOS local requests can display a new banner even with the same ID.
      if (Platform.isMacOS && notification.silent) return;
      await _invoke<void>('show', {
        'id': notification.id,
        'body': notification.body,
        'urgent': notification.urgent,
        'silent': notification.silent,
        'expiresAt': notification.expiresAt?.millisecondsSinceEpoch,
      });
    }
    if (desktop && notification.urgent) {
      if (_ringing != null && _ringing != notification.id) await _stopRing();
      await _invoke<void>('attention', true);
      await reveal();
      await _startRing(notification.id);
    }
  }

  Future<void> _showLinux(PresentedNotification value) async {
    try {
      if (_linux == null) {
        final plugin = LinuxFlutterLocalNotificationsPlugin();
        final initialized = await plugin.initialize(
          settings: const LinuxInitializationSettings(
            defaultActionName: '打开 BB',
          ),
          onDidReceiveNotificationResponse: (response) {
            if (response.payload case final id?) _activations.add(id);
          },
        );
        if (initialized != true) return;
        _linux = plugin;
      }
      final id = _linuxIds.putIfAbsent(value.id, () => ++_sequence);
      await _linux!.show(
        id: id,
        title: 'BB',
        body: value.body,
        payload: value.id,
        notificationDetails: LinuxNotificationDetails(
          urgency: value.urgent
              ? LinuxNotificationUrgency.critical
              : LinuxNotificationUrgency.normal,
          suppressSound: value.urgent || value.silent,
          sound: value.urgent ? null : ThemeLinuxSound('message-new-instant'),
        ),
      );
    } on Exception {
      // There may be a display server without a notification daemon.
    }
  }

  @override
  Future<void> cancel(String id) async {
    if (_ringing == id) await _stopRing();
    if (Platform.isLinux) {
      final linuxId = _linuxIds.remove(id);
      if (linuxId != null) await _linux?.cancel(id: linuxId);
    } else {
      await _invoke<void>('cancel', id);
    }
  }

  Future<void> _startRing(String id) async {
    if (_ringing == id) return;
    if (_ringing != null) await _stopRing();
    _ringing = id;
    try {
      final directory = await getApplicationCacheDirectory();
      await directory.create(recursive: true);
      final sound = _ringFile ??= File('${directory.path}/bb-call-ring-v1.wav');
      if (!await sound.exists()) {
        final data = await rootBundle.load('assets/call-ring.wav');
        await sound.writeAsBytes(
          data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
        );
      }
      final player = _player = mdk.Player();
      if (Platform.isLinux) player.setProperty('audio.renderer', 'ALSA');
      player
        ..media = sound.path
        ..loop = -1;
      if (await player.prepare().timeout(const Duration(seconds: 3)) >= 0) {
        player.state = mdk.PlaybackState.playing;
      }
    } on Exception {
      await _stopRing();
    }
  }

  Future<void> _stopRing() async {
    _ringing = null;
    final player = _player;
    _player = null;
    if (player != null) {
      player.state = mdk.PlaybackState.stopped;
      await player.disposeAsync();
    }
    if (desktop && !desktopDisabled) await _invoke<void>('attention', false);
  }

  Future<bool> lease(
    Map<String, String> owner, {
    required bool active,
    bool retire = true,
  }) async =>
      Platform.isAndroid &&
      (await _invoke<bool>(
            active
                ? 'retain'
                : retire
                ? 'release'
                : 'suspend',
            owner,
          ) ??
          false);

  Future<void> dismissLockscreen() async {
    if (Platform.isAndroid) await _invoke<void>('dismissLockscreen');
  }

  Future<Map<String, bool>> androidPermissions() async =>
      await _channel.invokeMapMethod<String, bool>('permissions') ?? const {};

  Future<void> requestAndroidPermission(String kind) =>
      _invoke<void>('permission', kind);

  Future<T?> _invoke<T>(String method, [Object? data]) async {
    try {
      return await _channel.invokeMethod<T>(method, data);
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }
}
