import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' show ImageByteFormat;

import 'package:bb_client/app.dart';
import 'package:bb_client/models/auth_models.dart';
import 'package:bb_client/models/conversation_models.dart';
import 'package:bb_client/models/voice_call.dart';
import 'package:bb_client/services/auth_api_client.dart';
import 'package:bb_client/services/auth_service.dart';
import 'package:bb_client/services/chat_api_client.dart';
import 'package:bb_client/services/heartbeat_controller.dart';
import 'package:bb_client/services/http_transport.dart';
import 'package:bb_client/services/voice_call_controller.dart';
import 'package:bb_client/ui/chat/users_view.dart';
import 'package:bb_client/ui/chat/voice_call_view.dart';
import 'package:bb_client/ui/home_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import '../test/support/application_chat_fixture.dart';
import '../test/support/fake_auth_gateway.dart';
import '../test/support/fake_profile_gateway.dart';

/// Runs the same data and gestures for the baseline and candidate evidence.
/// Only the candidate assertions depend on the feature being present.
Future<void> runConversationRecoveryProbe(WidgetTester tester) async {
  final output = Platform.environment['BB_DEA661_SCREENSHOTS'];
  final baseline = Platform.environment['BB_DEA661_BASELINE'] == '1';
  final camera = GlobalKey();
  Future<void> capture(String name) async {
    if (output == null) return;
    final boundary =
        camera.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final image = await boundary.toImage();
    try {
      final bytes = await image.toByteData(format: ImageByteFormat.png);
      await File('$output/$name.png').writeAsBytes(bytes!.buffer.asUint8List());
    } finally {
      image.dispose();
    }
  }

  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  tester.view.devicePixelRatio = 1;
  for (final (label, size, scale) in [
    ('desktop', const Size(1440, 900), 1.0),
    ('390', const Size(390, 844), 1.0),
    ('390-2x', const Size(390, 844), 2.0),
  ]) {
    final fixture = _SummaryFixture();
    final user = fixture.chat.session.user!;
    final api = _ProbeAuth();
    final heartbeat = HeartbeatController(
      auth: AuthService(api: api, session: fixture.chat.session),
    );
    final profile = FakeProfileGateway();
    var now = DateTime.utc(2026, 12, 6, 12);
    final voice = VoiceCallController(
      session: fixture.chat.session,
      api: _FaultingVoice(() => now),
      peerName: (_, _) async => '林麦',
      clock: () => now,
    );
    try {
      tester.view.physicalSize = size;
      await tester.pumpWidget(
        RepaintBoundary(
          key: camera,
          child: MaterialApp(
            debugShowCheckedModeBanner: false,
            locale: const Locale('zh', 'CN'),
            theme: buildAppTheme(),
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context)
                  .copyWith(textScaler: TextScaler.linear(scale)),
              child: child!,
            ),
            home: VoiceCallLayer(
              calls: voice,
              child: HomeView(
                user: user,
                profile: profile,
                auth: FakeAuthGateway(),
                heartbeat: heartbeat,
                chat: fixture.chat,
                groups: fixture.groups,
                shared: fixture.shared,
                onFindUser: () {},
                onSessionExpired: () {},
                onSignedOut: (_) {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      // Headless X11 has no window manager to report keyboard focus.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(fixture.seenWrites, 0, reason: 'including desktop auto-selection');
      if (!baseline) {
        expect(find.byIcon(Icons.call_missed_rounded), findsOneWidget);
        expect(find.text('未接来电'), findsOneWidget);
        expect(find.text('我：对方未接听'), findsOneWidget);
        expect(find.byKey(HomeView.findUserKey), findsOneWidget);
        expect(find.byKey(HomeView.groupMenuKey), findsOneWidget);
        expect(find.byKey(UsersListView.onlineOnlyKey), findsOneWidget);
      }
      await capture('$label-list');

      final row = find.byKey(UsersListView.rowKey(appOtherUser));
      final redIcon = find.descendant(
        of: row,
        matching: find.byIcon(Icons.call_missed_rounded),
      );
      Finder preview(String text) =>
          find.descendant(of: row, matching: find.text(text));
      await tester.tap(row);
      await tester.pumpAndSettle();
      if (!baseline) {
        expect(fixture.seenWrites, 1, reason: '$label active row opened');
        expect(fixture.seenBody, {'conversation_id': appDirect, 'position': 2});
        expect(fixture.seenAuthorization, 'Bearer test-token');
        expect(fixture.seenPosition, isNull);
        expect(
          find.textContaining('未接'),
          findsWidgets,
          reason: 'the transcript still contains a call record',
        );
      }
      if (size.width < 700) {
        await tester.pageBack();
        await tester.pumpAndSettle();
      }
      await capture('$label-seen');
      if (!baseline) {
        expect(redIcon, findsNothing);
        expect(
          preview('林麦：先发的可见正文'),
          findsOneWidget,
          reason: '$label, ACK pending',
        );
        expect(fixture.seenPosition, isNull);
        expect(fixture.seenWrites, 1);
      }
      fixture.seenAck.complete();
      await tester.pumpAndSettle();
      if (!baseline) {
        expect(fixture.seenPosition, 2);
        expect(preview('林麦：先发的可见正文'), findsOneWidget);
      }

      // Leave this chat before the next call. A call in the active chat is
      // already being viewed and should be cleared automatically.
      if (size.width >= 700) {
        await tester.tap(find.byKey(UsersListView.rowKey(appLocalUser)));
        await tester.pumpAndSettle();
      }
      fixture.historySize = 3;
      fixture.chat.invalidateCallSummary(
        ServerEvent(
          eventId: 1,
          type: 'call.changed',
          occurredAt: now,
          conversation: ConversationRef.parseId(appDirect),
          call: VoiceCall.fromJson({
            'call_id': '3' * 32,
            'caller': voicePeerJson(_peer),
            'callee': voicePeerJson(_self),
            'peer_user_id': appOtherUser,
            'peer_origin': {'instance_id': _peer.instanceId, 'domain': null},
            'state': 'ended',
            'state_version': 2,
            'ice_generation': 0,
            'expires_at': now.millisecondsSinceEpoch ~/ 1000,
            'accepted_here': false,
            'selected': false,
            'end_reason': 'missed',
          }),
        ),
      );
      await tester.pumpAndSettle();
      if (!baseline) {
        expect(
          redIcon,
          findsOneWidget,
          reason: '$label, a newer call at position 3',
        );
        expect(preview('未接来电'), findsOneWidget);
        expect(fixture.seenWrites, 1);
      }

      api.failing = true;
      for (var i = 0; i < 3; i++) {
        await heartbeat.beatNow();
      }
      await tester.pumpAndSettle();
      expect(find.byKey(HomeView.reconnectingBannerKey), findsOneWidget);
      await capture('$label-reconnect');
      api.failing = false;
      await heartbeat.beatNow();
      await tester.pumpAndSettle();
      expect(find.byKey(HomeView.reconnectingBannerKey), findsNothing);

      await voice.inviteUser(
        appOtherUser,
        ConversationRef.parseId(appDirect),
        '林麦',
      );
      await voice.tick();
      if (!baseline) expect(voice.call, isNotNull);
      now = now.add(const Duration(seconds: 13));
      await voice.tick();
      await tester.pumpAndSettle();
      expect(voice.error, isNotNull);
      if (!baseline) expect(voice.error, contains('通话信令连接中断'));
      await capture('$label-voice');
      expect(tester.takeException(), isNull);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      voice.dispose();
      heartbeat.dispose();
      if (!fixture.seenAck.isCompleted) fixture.seenAck.complete();
      await fixture.chat.dispose();
      fixture.groups.dispose();
    }
  }
}

class _SummaryFixture extends ApplicationChatFixture {
  _SummaryFixture() : super(includeSameNumberLocal: true) {
    historySize = 2;
  }

  final seenAck = Completer<void>();
  int seenWrites = 0;
  int? seenPosition;
  Map<String, dynamic>? seenBody;
  String? seenAuthorization;

  static const _priorBody = '先发的可见正文';

  Map<String, Object> _preview(
    String text, {
    required int position,
    bool mine = false,
  }) => {
    'id': 'direct-$position',
    'sender_account': mine ? appSelfAccount : '10000002',
    'sender_id': mine ? appSelfId : appOtherUser,
    'sender_username': mine ? 'Viewer' : '林麦',
    'preview_body': text,
  };

  @override
  Map<String, dynamic> user(String id) {
    final prior = _preview(_priorBody, position: 1);
    final unread = historySize > (seenPosition ?? 0);
    final selected = unread ? _preview('未接听', position: historySize) : prior;
    return {
      ...super.user(id),
      'username': id == appOtherUser ? '林麦' : '周宁',
      'last_contact_at': id == appOtherUser
          ? '2026-12-06T11:55:00Z'
          : '2026-12-06T11:50:00Z',
      if (id == appOtherUser) ...{
        'last_message': selected,
        'preview_message': selected,
        if (unread) ...{
          'missed_call_unread': {'position': historySize},
          'fallback_preview': prior,
        },
      } else
        'last_message': _preview('对方未接听', position: 2, mine: true),
    };
  }

  @override
  Map<String, dynamic> group(String id) => {
    ...super.group(id),
    if (id == appLocalGroup) 'preview_message': null,
    if (id == appOtherGroup) 'preview_pending': true,
  };

  @override
  Map<String, dynamic> message(
    String id, {
    int position = 1,
    bool mine = false,
    String? text,
  }) => {
    ...super.message(
      id,
      position: position,
      mine: mine,
      text: id == appDirect ? (position == 1 ? _priorBody : '未接听') : text,
    ),
    if (id == appDirect && position > 1) ...{
      'kind': 'call_record',
      'call_record': {
        'call_id': '$position' * 32,
        'caller': voicePeerJson(_peer),
        'callee': voicePeerJson(_self),
        'direction': 'incoming',
        'reason': 'missed',
      },
    },
  };

  @override
  Future<TransportResponse> send(
    String method,
    Uri url, {
    required String service,
    required Duration timeout,
    required int maxBytes,
    Map<String, String> headers = const {},
    List<int>? body,
    RequestCancellation? cancellation,
    void Function(int, int?)? onProgress,
    bool recoverable = false,
    bool retryRead = false,
  }) async {
    if (method == 'POST' &&
        url.path == '/chat/app/conversations/missed-calls/seen') {
      final payload = jsonDecode(utf8.decode(body!)) as Map<String, dynamic>;
      seenBody = payload;
      seenAuthorization = headers[HttpHeaders.authorizationHeader];
      seenWrites++;
      await seenAck.future;
      seenPosition = payload['position'] as int;
      return TransportResponse(
        200,
        Uint8List.fromList(
          utf8.encode(jsonEncode({'seen_through_position': seenPosition})),
        ),
        const {},
      );
    }
    return super.send(
      method,
      url,
      service: service,
      timeout: timeout,
      maxBytes: maxBytes,
      headers: headers,
      body: body,
      cancellation: cancellation,
      onProgress: onProgress,
    );
  }
}

final VoicePeer _self = (instanceId: 'a' * 64, userId: '1' * 32);
final VoicePeer _peer = (instanceId: 'a' * 64, userId: '2' * 32);

class _ProbeAuth extends AuthApiClient {
  _ProbeAuth() : super(baseUri: Uri.parse('http://127.0.0.1:1'));
  bool failing = false;

  @override
  Future<void> heartbeat(String token) async {
    if (failing) throw upstreamUnavailable;
  }
}

class _FaultingVoice extends ChatApiClient {
  _FaultingVoice(this.clock) : super(baseUri: Uri.parse('http://127.0.0.1:1'));
  final DateTime Function() clock;

  @override
  Future<ServerEventPage> events({
    required String token,
    int afterEventId = 0,
    int limit = 100,
    bool includeGroups = false,
    bool includeCalls = false,
    bool includeFederation = false,
    bool includeNoticeChanges = false,
  }) async => const ServerEventPage(nextEventId: 0, hasMore: false, items: []);

  @override
  Future<Map<String, dynamic>> voiceRequest(
    String token,
    String action,
    Map<String, dynamic> body,
  ) async {
    if (action != 'invite-user') throw upstreamUnavailable;
    return {
      'call': {
        'call_id': '4' * 32,
        'caller': voicePeerJson(_self),
        'callee': voicePeerJson(_peer),
        'peer_user_id': appOtherUser,
        'peer_origin': {'instance_id': _peer.instanceId, 'domain': null},
        'state': 'ringing',
        'state_version': 1,
        'ice_generation': 0,
        'expires_at': clock().millisecondsSinceEpoch ~/ 1000 + 45,
        'accepted_here': false,
        'selected': true,
      },
    };
  }
}
