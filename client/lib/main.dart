import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import 'app.dart';
import 'config/client_config.dart';
import 'config/session_path.dart';
import 'foreground_recovery.dart';
import 'services/auth_api_client.dart';
import 'services/auth_service.dart';
import 'services/auth_session.dart';
import 'services/voice_call_controller.dart';
import 'services/notification_runtime.dart';
import 'services/os_notification_platform.dart';
import 'services/chat_api_client.dart';
import 'services/chat_service.dart';
import 'services/group_service.dart';
import 'services/heartbeat_controller.dart';
import 'services/private_cache_cleanup.dart';
import 'services/profile_api_client.dart';
import 'services/profile_service.dart';
import 'services/server_address_store.dart';
import 'services/space_api_client.dart';
import 'services/space_service.dart';
import 'services/session_store.dart';
import 'ui/chat/chat_drafts.dart';
import 'ui/notifications/os_notification_settings.dart';
import 'ui/server_setup_page.dart';
import 'ui/server_settings_scope.dart';
import 'ui/space/space_gateway.dart';
import 'ui/updates/update_scope.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  final File sessionFile = await _resolveSessionFile();
  // The update stack lives above the authentication/server-address services so
  // one process owns exactly one controller and one startup check.
  runApp(
    UpdateScope(
      child: BbRoot(
        sessionFile: sessionFile,
        addressStore: ServerAddressStore(_serverAddressFile(sessionFile)),
        compiledAddress: compiledServerAddress(),
      ),
    ),
  );
}

/// Owns the chosen server address and the service stack built against it.
///
/// Address resolution order: saved value, then a compiled `BB_API_BASE_URL`,
/// then the setup screen. Changing the address tears the stack down, clears the
/// credential that belonged to the old server, and builds a new one.
class BbRoot extends StatefulWidget {
  const BbRoot({
    super.key,
    required this.sessionFile,
    required this.addressStore,
    this.compiledAddress,
  });

  final File sessionFile;
  final ServerAddressStore addressStore;
  final Uri? compiledAddress;

  @override
  State<BbRoot> createState() => _BbRootState();
}

class _BbRootState extends State<BbRoot> {
  _AppServices? _services;
  OsNotificationPlatform? _notificationPlatform;
  Uri? _address;
  bool _loading = true;
  bool _changing = false;

  /// GUI-only lifecycle bridge. The standalone Dart entry never installs it.
  late final ForegroundRecovery _foregroundRecovery = ForegroundRecovery(
    networkAddresses: () async => {
      for (final interface in await NetworkInterface.list())
        for (final address in interface.addresses)
          '${interface.name}:${address.address}',
    },
    onNetworkChanged: () {
      final services = _services;
      if (services == null) return;
      services.auth.api.networkChanged();
      services.chat.networkChanged();
      services.notifications?.networkChanged();
      _refreshHeartbeat();
    },
    onResumeStarting: _refreshHeartbeat,
    onResumed: () async {
      final services = _services;
      if (services == null || !services.auth.session.hasToken) return;
      await Future.wait([
        services.chat.resumeForCurrentSession(),
        if (services.notifications case final notifications?)
          notifications.refreshPermissions(),
      ]);
    },
  );

  void _refreshHeartbeat() {
    final heartbeat = _services?.heartbeat;
    if (heartbeat == null) return;
    heartbeat.invalidate();
    unawaited(heartbeat.beatNow());
  }

  @override
  void initState() {
    super.initState();
    _foregroundRecovery.attach();
    unawaited(_restore());
  }

  @override
  void dispose() {
    _foregroundRecovery.detach();
    unawaited(_services?.dispose());
    super.dispose();
  }

  Future<void> _restore() async {
    if (!Platform.environment.containsKey('FLUTTER_TEST')) {
      final platform = _notificationPlatform = OsNotificationPlatform(
        prepareExit: () async {
          await _services?.dispose();
        },
      );
      await platform.initialize();
    }
    final Uri? saved = await widget.addressStore.read();
    final Uri? resolved = saved ?? widget.compiledAddress;
    if (resolved == null) {
      if (mounted) {
        setState(() => _loading = false);
      }
      return;
    }
    final _AppServices services = await _AppServices.create(
      resolved,
      widget.sessionFile,
      _notificationPlatform,
    );
    if (!mounted) {
      await services.dispose();
      return;
    }
    setState(() {
      _services = services;
      _address = resolved;
      _loading = false;
    });
  }

  /// Persists [address] and rebuilds everything against it.
  ///
  /// Throws when the address cannot be saved so [ServerSetupPage] can report it
  /// instead of pretending the client reconnected.
  Future<void> _connect(Uri address) async {
    final _AppServices? previous = _services;
    final bool changed = address != _address;
    if (previous != null && ChatDrafts.instance.hasSession(previous.chat)) {
      throw StateError('请先发送或清空聊天草稿，再切换服务器。');
    }
    if (changed) {
      if (previous != null) {
        unawaited(previous.calls.end());
        previous.heartbeat.stop();
        await previous.auth.retire();
      }
      await widget.addressStore.write(address);
    }
    if (previous != null) {
      setState(() {
        _loading = true;
        _services = null;
      });
      await previous.dispose();
    }
    final _AppServices services = await _AppServices.create(
      address,
      widget.sessionFile,
      _notificationPlatform,
    );
    if (!mounted) {
      await services.dispose();
      return;
    }
    setState(() {
      _services = services;
      _address = address;
      _loading = false;
      _changing = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final _AppServices? services = _services;
    if (services != null && !_changing) {
      return ServerSettingsScope(
        onChange: () => setState(() => _changing = true),
        child: NotificationScope(
          runtime: services.notifications,
          child: BbClientApp(
            key: ValueKey<Uri>(services.baseUri),
            authGateway: services.auth,
            profile: services.profile,
            heartbeat: services.heartbeat,
            chat: services.chat,
            groups: services.groups,
            shared: services.shared,
            calls: services.calls,
            callNavigator: services.callNavigator,
            space: SpaceServiceGateway(
              services.space,
              mediaDisk: services.chat.mediaDisk,
            ),
          ),
        ),
      );
    }
    if (_loading) {
      return MaterialApp(
        title: 'BB',
        debugShowCheckedModeBanner: false,
        theme: buildAppTheme(),
        home: const Scaffold(body: Center(child: CircularProgressIndicator())),
      );
    }
    return MaterialApp(
      title: 'BB',
      debugShowCheckedModeBanner: false,
      theme: buildAppTheme(),
      home: ServerSetupPage(
        initialAddress: _address,
        changing: _address != null,
        onSubmit: _connect,
        onCancel: _address == null
            ? null
            : () => setState(() => _changing = false),
      ),
    );
  }
}

/// The services that depend on the server address, built and disposed as one
/// unit so a server switch cannot leave the previous poller running.
class _AppServices {
  _AppServices._({
    required this.baseUri,
    required this.auth,
    required this.profile,
    required this.heartbeat,
    required this.chat,
    required this.groups,
    required this.shared,
    required this.space,
    required this.calls,
    this.notifications,
  });

  final Uri baseUri;
  final AuthService auth;
  final ProfileService profile;
  final HeartbeatController heartbeat;
  final ChatService chat;
  final GroupService groups;
  final SharedConversationService shared;
  final SpaceService space;
  final VoiceCallController calls;
  final NotificationRuntime? notifications;
  Future<void>? _disposal;
  final callNavigator = GlobalKey<NavigatorState>();

  static Future<_AppServices> create(
    Uri baseUri,
    File sessionFile,
    OsNotificationPlatform? platform,
  ) async {
    final session = AuthSession();
    final store = SessionStore(sessionFile);
    final caches = ClientPrivateCaches(
      sessionFile: sessionFile,
      server: baseUri,
      session: session,
      avatarRoot: _configuredCacheDirectory(
        const String.fromEnvironment('BB_AVATAR_CACHE_DIR'),
        'BB_AVATAR_CACHE_DIR',
      ),
      chatRoot: _configuredCacheDirectory(
        const String.fromEnvironment('BB_CHAT_CACHE_DIR'),
        'BB_CHAT_CACHE_DIR',
      ),
      legacyMediaRoot: () async {
        if (Platform.environment.containsKey('FLUTTER_TEST')) return null;
        return Directory.fromUri(
          (await getApplicationCacheDirectory()).uri.resolve('space-media/'),
        );
      },
    );
    final chat = ChatService(
      api: ChatApiClient(
        baseUri: baseUri,
        application: true,
        voiceHistory: true,
      ),
      session: session,
      webSocketHints: platform == null,
      ledger: await caches.openLedger(claimLegacy: true),
      cacheRoot: caches.chatDirectory,
      mediaDisk: caches.media,
      groupAvatarCache: caches.groupAvatars,
      attachmentCacheRoot: () async {
        try {
          final directory = await getApplicationCacheDirectory();
          return Directory.fromUri(directory.uri.resolve('chat-attachments/'));
        } on MissingPluginException {
          return null;
        }
      },
    );
    Future<void> clearPrivateCaches(String? account) async {
      await Future.wait([
        caches.clearAccount(account, downloads: chat.downloads),
        chat.clearOpenedAttachments(account),
      ]);
    }

    final AuthService auth = AuthService(
      api: AuthApiClient(baseUri: baseUri),
      session: session,
      store: store,
      clearPrivateCaches: clearPrivateCaches,
    );
    final ProfileService profile = ProfileService(
      api: ProfileApiClient(baseUri: baseUri),
      auth: auth,
      cache: caches.avatars,
    );
    final HeartbeatController heartbeat = HeartbeatController(auth: auth);
    chat.onAuthenticatedActivity = heartbeat.authenticatedActivity;
    chat.start();
    final SpaceService space = SpaceService(
      api: SpaceApiClient(baseUri: baseUri),
      session: session,
      chat: chat,
    );
    final calls = VoiceCallController(
      session: session,
      api: chat.api,
      heartbeat: heartbeat,
      onCallEvent: chat.invalidateCallSummary,
      externalEventReplay: platform != null,
      peerName: (token, userId) async =>
          (await profile.api.fetchDirectoryProfile(
            token: token,
            userId: userId,
          )).username,
    );
    calls.start();
    final notifications = platform == null
        ? null
        : NotificationRuntime(
            session: session,
            api: chat.api,
            platform: platform,
            directory: sessionFile.parent,
            onCall: calls.applyEvent,
            onAuthenticatedActivity: heartbeat.authenticatedActivity,
            recoverRinging: calls.recoverRinging,
            isRinging: (id) =>
                id != null &&
                calls.call?.id == id &&
                calls.incoming &&
                calls.call?.state.name == 'ringing',
          );
    if (notifications != null) {
      calls.addListener(() {
        if (!calls.incoming ||
            calls.call?.state.name != 'ringing' ||
            calls.answering) {
          unawaited(notifications.cancelCalls());
        }
      });
      unawaited(notifications.refreshPermissions());
    }
    return _AppServices._(
      baseUri: baseUri,
      auth: auth,
      profile: profile,
      heartbeat: heartbeat,
      chat: chat,
      groups: chat.groups,
      shared: chat.sharedConversations,
      space: space,
      calls: calls,
      notifications: notifications,
    );
  }

  Future<void> dispose() => _disposal ??= _dispose();

  Future<void> _dispose() async {
    calls.dispose();
    await notifications?.dispose();
    heartbeat.stop();
    // Teardown is not consent to discard unsaved content. Server changes are
    // refused above while drafts exist; account drafts remain isolated.
    await chat.dispose(waitForDownloads: auth.session.hasToken);
  }
}

File _serverAddressFile(File sessionFile) {
  return File('${sessionFile.parent.path}${Platform.pathSeparator}server.json');
}

/// Session file location.
///
/// Desktop keeps the resolver shared with the standalone Dart entry so both
/// processes read the same credential. Android/iOS have no home directory in
/// pure Dart, so the Flutter app resolves the platform app-support directory.
/// `BB_SESSION_FILE` still overrides everything.
Future<File> _resolveSessionFile() async {
  final String? override = sessionFileFromEnvironment();
  if (override != null) {
    return File(override).absolute;
  }
  if (Platform.isAndroid || Platform.isIOS) {
    final Directory directory = await getApplicationSupportDirectory();
    return File('${directory.path}${Platform.pathSeparator}session.json');
  }
  return File(defaultDesktopSessionFilePath());
}

Directory? _configuredCacheDirectory(String compiled, String variable) {
  final override = compiled.trim().isNotEmpty
      ? compiled.trim()
      : Platform.environment[variable]?.trim();
  return override == null || override.isEmpty
      ? null
      : Directory(override).absolute;
}
