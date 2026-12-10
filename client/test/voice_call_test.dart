import 'dart:async';

import 'package:bb_client/app.dart';
import 'package:bb_client/models/auth_models.dart';
import 'package:bb_client/models/chat_models.dart' show MessagePage;
import 'package:bb_client/models/conversation_models.dart';
import 'package:bb_client/models/voice_call.dart';
import 'package:bb_client/services/auth_api_client.dart';
import 'package:bb_client/services/auth_service.dart';
import 'package:bb_client/services/auth_session.dart';
import 'package:bb_client/services/chat_api_client.dart';
import 'package:bb_client/services/heartbeat_controller.dart';
import 'package:bb_client/services/voice_call_controller.dart';
import 'package:bb_client/services/voice_media.dart';
import 'package:bb_client/ui/chat/voice_call_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

final _peer = (instanceId: '1' * 64, userId: 'a' * 32);
final _self = (instanceId: '2' * 64, userId: 'b' * 32);
final _address = ConversationRef.parseId('dm:${'c' * 64}');
final _now = DateTime.utc(2026, 12, 6);

void main() {
  late AuthSession session;
  late _Api api;
  late _Audio audio;
  late VoiceCallController calls;
  late DateTime time;

  setUp(() {
    time = _now;
    session = AuthSession()
      ..establish(
        token: 'test',
        user: const AuthUser(account: '10000001', username: '自己'),
      );
    api = _Api();
    audio = _Audio();
    calls = VoiceCallController(
      session: session,
      api: api,
      clock: () => time,
      peerName: (_, id) async {
        expect(id, '3' * 64);
        return '远程昵称远程昵称远程昵称远程昵称';
      },
      openMedia: (configuration, candidate, _) async {
        expect(configuration['iceTransportPolicy'], 'all');
        candidate({'candidate': 'local-ice', 'sdp_mline_index': 0});
        return audio;
      },
    );
  });

  tearDown(() => calls.dispose());

  for (final lost in [false, true]) {
    testWidgets('foreground exit after accepted call, receipt lost: $lost', (
      tester,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          home: VoiceCallLayer(calls: calls, child: const Scaffold()),
        ),
      );
      await calls.tick();
      await tester.pumpAndSettle();
      api.loseAcceptReceipt = lost;
      await tester.tap(find.text('接听'));
      await tester.pumpAndSettle();
      expect(api.phase, 'connecting');
      expect(calls.answering, lost);
      api.loseAcceptReceipt = false;
      api.lookupAvailable = true;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      await tester.pump();
      await tester.pump();
      expect(calls.call, isNull);
      expect(
        api.phase,
        'ended',
        reason: 'accepted unencrypted call released on foreground exit must close at the authority',
      );
      expect(api.actions, ['accept', if (lost) 'reject', 'hangup']);
      expect(audio.captureRequests, 0);
    });
  }

  testWidgets(
    'foreground exit leaves an untouched ring available to another device',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: VoiceCallLayer(calls: calls, child: const Scaffold()),
        ),
      );
      await calls.tick();
      await tester.pumpAndSettle();
      expect(find.text('接听'), findsOneWidget);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      await tester.pumpAndSettle();
      expect(calls.call, isNull);
      expect(api.actions, isEmpty);
      expect(api.phase, 'ringing');

      time = time.add(const Duration(seconds: 1));
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(calls.call?.id, api.callId);
      expect(find.text('接听'), findsOneWidget);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      await tester.pumpAndSettle();
      final otherSession = AuthSession()
        ..establish(token: 'other-device', user: session.user!);
      final otherCalls = VoiceCallController(
        session: otherSession,
        api: api,
        peerName: (_, _) async => '远程对方',
        clock: () => time,
      );
      addTearDown(otherCalls.dispose);
      await otherCalls.tick();
      expect(otherCalls.call?.id, api.callId);
      await otherCalls.accept();
      expect(otherCalls.call?.state, VoiceCallState.connecting);
      expect(api.actions, ['accept']);
      expect(calls.call, isNull);
    },
  );

  test(
    'accepted call recovers from lost response when receipt lookup succeeds',
    () async {
      await calls.tick();
      api.loseAcceptReceipt = true;
      api.lookupAvailable = true;
      await calls.accept();
      expect(calls.call?.state, VoiceCallState.connecting);
      expect(api.resolvedOperation, api.acceptOperation);
    },
  );

  test(
    'accepted call survives lost response and transient receipt lookup failure',
    () async {
      await calls.tick();
      expect(calls.incoming, true);
      api.loseAcceptReceipt = true;
      await calls.accept();
      expect(api.phase, 'connecting');
      expect(api.resolvedOperation, api.acceptOperation);
      expect(calls.answering, true);
      expect(audio.captureRequests, 0);
      time = time.add(const Duration(seconds: 1));
      api.loseAcceptReceipt = false;
      await calls.tick();
      await calls.tick();
      expect(
        calls.call?.id,
        api.callId,
        reason: 'accepted endpoint must recover within the live lease',
      );
      expect(calls.call?.state, VoiceCallState.active);
      expect(calls.answering, false);
      expect(api.acceptRequests, hasLength(1));
      expect(audio.remote, ['offer', 'remote-ice']);
    },
  );

  for (final committed in [false, true]) {
    test(
      'accept reuses its original fence while events lag (committed: $committed)',
      () async {
        await calls.tick();
        api
          ..loseAcceptReceipt = true
          ..blockAccept = !committed
          ..deferCallChanges = true;
        await calls.accept();
        await calls.accept();
        await calls.tick();
        expect(calls.answering, true);
        expect(api.acceptRequests, hasLength(1));
        expect(
          api.resolvedOperation,
          api.acceptRequests.single['operation_id'],
        );
        expect(audio.captureRequests, 0);

        time = time.add(const Duration(seconds: 1));
        api
          ..blockAccept = false
          ..lookupAvailable = true;
        await calls.tick();
        expect(api.acceptRequests, [
          api.acceptRequests.first,
          api.acceptRequests.first,
        ]);
        expect(api.resolvedOperation, api.acceptOperation);
        expect(calls.call?.state, VoiceCallState.connecting);
        expect(calls.answering, false);
        await calls.tick();
        expect(calls.call?.id, api.callId);
        expect(calls.call?.state, VoiceCallState.active);
      },
    );
  }

  test('late accept receipt cannot extend the recovery budget', () async {
    await calls.tick();
    api
      ..loseAcceptReceipt = true
      ..deferCallChanges = true;
    await calls.accept();

    final lookupStarted = Completer<void>();
    final unblockLookup = Completer<void>();
    api
      ..lookupAvailable = true
      ..beforeAcceptLookup = () {
        lookupStarted.complete();
        return unblockLookup.future;
      };
    time = time.add(const Duration(seconds: 1));
    final retry = calls.tick();
    await lookupStarted.future;
    time = time.add(const Duration(seconds: 11));
    unblockLookup.complete();
    await retry;
    api.deferCallChanges = false;
    await calls.tick();
    expect(calls.call, isNull);
    expect(calls.answering, false);
    expect(calls.error, contains('信令连接中断'));
    expect(audio.captureRequests, 0);
  });

  test(
    'cancelling during receipt lookup prevents a late accept replay',
    () async {
      await calls.tick();
      final lookupStarted = Completer<void>();
      final unblockLookup = Completer<void>();
      api
        ..blockAccept = true
        ..lookupAvailable = true
        ..beforeAcceptLookup = () {
          lookupStarted.complete();
          return unblockLookup.future;
        };
      final accepting = calls.accept();
      await lookupStarted.future;
      await calls.end();
      api.blockAccept = false;
      unblockLookup.complete();
      await accepting;
      await calls.tick();
      expect(api.actions, ['accept', 'reject']);
      expect(api.phase, 'ended');
      expect(calls.call, isNull);
      expect(audio.captureRequests, 0);
    },
  );

  test(
    'accept reconciles with status after a stale fence and failed read',
    () async {
      await calls.tick();
      api
        ..staleAccept = true
        ..readStatus = (_) async => throw upstreamUnavailable;
      await calls.accept();
      expect(calls.answering, true);
      expect(api.acceptRequests, hasLength(1));

      time = time.add(const Duration(seconds: 1));
      api
        ..phase = 'connecting'
        ..readStatus = null;
      await calls.tick();
      expect(calls.call?.state, VoiceCallState.connecting);
      expect(calls.answering, false);
      expect(api.acceptRequests, hasLength(1));
    },
  );

  for (final cutoff in [
    (name: 'recovery budget', lease: 45, elapsed: 12),
    (name: 'local lease', lease: 3, elapsed: 3),
  ]) {
    test(
      'pending accept ends at the ${cutoff.name} even if a live event arrives',
      () async {
        api.leaseSeconds = cutoff.lease;
        await calls.tick();
        api
          ..leaseSeconds = 45
          ..loseAcceptReceipt = true;
        await calls.accept();
        expect(calls.answering, true);

        time = time.add(Duration(seconds: cutoff.elapsed));
        await calls.tick();
        expect(calls.call, isNull);
        expect(calls.answering, false);
        expect(calls.error, contains('信令连接中断'));
        expect(api.acceptRequests, hasLength(1));
        expect(audio.captureRequests, 0);
      },
    );
  }

  for (final invalidation in [
    'cancelled locally',
    'identity changed',
    'ended by peer',
    'selected elsewhere',
    'unauthenticated',
  ]) {
    test('pending accept stops when $invalidation', () async {
      await calls.tick();
      api.loseAcceptReceipt = true;
      await calls.accept();
      expect(calls.answering, true);
      switch (invalidation) {
        case 'cancelled locally':
          await calls.end();
          expect(api.actions, ['accept', 'reject', 'hangup']);
          expect(api.phase, 'ended');
        case 'identity changed':
          session.establish(
            token: 'replacement',
            user: const AuthUser(account: '10000002', username: '新用户'),
          );
        case 'ended by peer':
          api.phase = 'ended';
        case 'selected elsewhere':
          api.selected = false;
        case 'unauthenticated':
          api
            ..deferCallChanges = true
            ..beforeAcceptLookup = () async => throw const AuthFailure(
              status: 401,
              code: 'unauthenticated',
              message: 'invalid session',
            );
      }
      time = time.add(const Duration(seconds: 1));
      await calls.tick();
      if (invalidation == 'unauthenticated') {
        expect(calls.error, '登录已失效');
        api.deferCallChanges = false;
        time = time.add(const Duration(seconds: 1));
        await calls.tick();
      }
      expect(calls.call, isNull);
      expect(calls.answering, false);
      expect(audio.captureRequests, 0);
      expect(
        api.acceptRequests,
        hasLength(invalidation == 'unauthenticated' ? 2 : 1),
      );
    });
  }

  test('cold ring negotiates, buffers ICE, and stops on logout', () async {
    await calls.tick();
    expect(calls.incoming, true);
    expect(calls.name, startsWith('远程昵称'));
    expect(calls.call?.peerDomain, 'long.example.test');
    expect(calls.conversation, _address);
    expect(calls.encrypted, false);

    await calls.accept();
    await calls.tick();
    expect(api.actions, ['accept', 'answer', 'candidate', 'renew']);
    expect(audio.remote, ['offer', 'remote-ice']);
    expect(calls.micUnavailable, true);
    expect(calls.encrypted, true);
    expect(calls.relay, true);
    audio.permission = true;
    await calls.retryMicrophone();
    expect(calls.micUnavailable, false);
    calls.toggleMute();
    expect(audio.muted, true);

    session.clear();
    expect(calls.call, isNull);
    expect(audio.closed, true);
  });

  test('glare uses the authoritative incoming call and other-device accept stops ringing', () async {
    await calls.inviteUser('3' * 64, _address, '远程对方');
    expect(api.actions, ['invite-user']);
    expect(calls.call, isNull);
    await calls.tick();
    expect(calls.incoming, true);
    api
      ..phase = 'connecting'
      ..selected = false;
    await calls.tick();
    expect(calls.call, isNull);
    expect(audio.remote, isEmpty);
  });

  for (final redial in [false, true]) {
    test('lost invite response resumes as caller (redial: $redial)', () async {
      api
        ..outbound = true
        ..phase = 'connecting'
        ..loseFirstInviteResponse = true;
      if (redial) {
        final record = VoiceCallRecord.fromJson({
          'call_id': '5' * 32,
          'caller': voicePeerJson(_peer),
          'callee': voicePeerJson(_self),
          'direction': 'incoming',
          'reason': 'missed',
        });
        await calls.redial(record, _address, '对方');
      } else {
        await calls.inviteUser(
          '3' * 64,
          _address,
          '对方',
          recentMessage: '最近的消息',
        );
        expect(calls.recentMessage, '最近的消息');
      }
      final action = redial ? 'invite' : 'invite-user';
      expect(api.actions, [action, action]);
      expect(api.invites, hasLength(2));
      expect(api.invites.first['operation_id'], isNotEmpty);
      expect(api.invites.last, api.invites.first);
      expect(calls.call?.id, api.callId);
      expect(calls.call?.state, VoiceCallState.connecting);
      expect(calls.incoming, false);
      expect(calls.conversation, _address);
      expect(calls.name, '对方');

      await calls.tick();
      await calls.tick();
      expect(api.actions, [action, action, 'offer', 'candidate', 'renew']);
      expect(audio.remote, ['answer', 'remote-ice']);
      expect(calls.call?.id, api.callId);
      expect(calls.call?.state, VoiceCallState.active);
      expect(calls.error, isNull);
    });
  }

  for (final scenario in [
    (name: 'ended', phase: 'ended', outbound: true, selected: true),
    (
      name: 'other device',
      phase: 'connecting',
      outbound: true,
      selected: false,
    ),
    (
      name: 'accepted glare',
      phase: 'connecting',
      outbound: false,
      selected: true,
    ),
    (name: 'active', phase: 'active', outbound: true, selected: true),
  ]) {
    test(
      'invite reply does not take over a call that is ${scenario.name}',
      () async {
        api
          ..phase = scenario.phase
          ..outbound = scenario.outbound
          ..selected = scenario.selected
          ..loseFirstInviteResponse = true;
        await calls.inviteUser('3' * 64, _address, '对方');
        await calls.tick();
        expect(calls.call, isNull);
        expect(api.actions, ['invite-user', 'invite-user']);
        expect(audio.captureRequests, 0);
      },
    );
  }

  test(
    'caller rotates expiring TURN credentials through a new ICE generation',
    () async {
      api
        ..outbound = true
        ..turn = true;
      await calls.inviteUser('3' * 64, _address, '对方');
      expect(calls.call?.state, VoiceCallState.ringing);
      api.phase = 'connecting';
      await calls.tick();
      await calls.tick();
      expect(
        api.actions,
        containsAllInOrder(['invite-user', 'offer', 'candidate', 'renew']),
      );
      expect(calls.call?.state, VoiceCallState.active);

      time = _now.add(const Duration(seconds: 20));
      await calls.tick();
      expect(api.actions.last, 'ice_restart');
      expect(calls.call?.generation, 1);
    },
  );

  test('late failure from cancelled A preserves ringing B', () async {
    api.outbound = true;
    await calls.inviteUser('3' * 64, _address, '对方');
    final firstId = api.callId;
    expect(calls.call?.id, firstId);

    final requested = Completer<Object?>();
    final response = Completer<Map<String, dynamic>>();
    api.readStatus = (body) {
      requested.complete(body['call_id']);
      return response.future;
    };
    final polling = calls.tick();
    expect(await requested.future, firstId);
    await calls.end();
    expect(api.actions, contains('cancel'));

    final secondId = '5' * 32;
    api
      ..callId = secondId
      ..readStatus = null;
    await calls.inviteUser('3' * 64, _address, '对方');
    expect(calls.call?.id, secondId);

    response.completeError(
      const AuthFailure(status: 503, code: 'network_error', message: 'offline'),
    );
    await polling;
    expect(calls.call?.id, secondId);
    expect(calls.call?.state, VoiceCallState.ringing);
    expect(calls.error, isNull);
  });

  test(
    'transient signaling loss preserves media, persistent loss is bounded',
    () async {
      await calls.tick();
      await calls.accept();
      await calls.tick();
      expect(calls.encrypted, true);
      api.offline = true;
      await calls.tick();
      expect(calls.call, isNotNull);
      expect(audio.closed, false);
      time = time.add(const Duration(seconds: 2));
      api.offline = false;
      await calls.tick();
      expect(calls.encrypted, true);
      api.offline = true;
      await calls.tick();
      time = time.add(const Duration(seconds: 13));
      await calls.tick();
      expect(calls.call, isNull);
      expect(audio.closed, true);
      expect(calls.error, contains('通话信令连接中断'));
    },
  );

  test(
    'callee gives initial ICE 24 seconds and requests restart once',
    () async {
      audio.state = VoiceMediaState.failed;
      await calls.tick();
      await calls.accept();
      await calls.tick();
      time = time.add(const Duration(seconds: 23));
      await calls.tick();
      expect(calls.call, isNotNull);
      expect(api.actions, isNot(contains('ice_restart_request')));
      time = time.add(const Duration(seconds: 1));
      await calls.tick();
      await calls.tick();
      expect(
        api.actions.where((action) => action == 'ice_restart_request'),
        hasLength(1),
      );
      expect(
        api.signalQueries.map((query) => query['include_ice_restart_requests']),
        everyElement(isNull),
      );
      expect(calls.call?.generation, 0);
      time = time.add(const Duration(seconds: 10));
      await calls.tick();
      expect(calls.call, isNull);
      expect(calls.error, contains('未配置可用的 TURN'));
    },
  );

  test(
    'a brief established-media disconnect does not request restart',
    () async {
      await calls.tick();
      await calls.accept();
      await calls.tick();
      audio.state = VoiceMediaState.disconnected;
      await calls.tick();
      time = time.add(const Duration(seconds: 3));
      await calls.tick();
      audio.state = VoiceMediaState.connected;
      await calls.tick();
      expect(api.actions, isNot(contains('ice_restart_request')));
      expect(calls.encrypted, true);
    },
  );

  test(
    'caller consumes the opted-in restart signal and resets the cursor',
    () async {
      api.outbound = true;
      await calls.inviteUser('3' * 64, _address, '对方');
      api.phase = 'connecting';
      await calls.tick();
      expect(api.signalQueries.single['include_ice_restart_requests'], true);
      api.restartSignal = true;
      await calls.tick();
      expect(calls.call?.generation, 1);
      api.restartSignal = false;
      await calls.tick();
      expect(api.signalQueries.last['after_cursor'], 0);
      expect(api.signalQueries.last['ice_generation'], 1);
      expect(
        api.actions.where((action) => action == 'ice_restart'),
        hasLength(1),
      );
      expect(
        calls.diagnostics.any(
          (event) => event.generation == 1 && event.status == 200,
        ),
        true,
      );
    },
  );

  test(
    'caller downgrades an older signals endpoint after validation rejection',
    () async {
      api
        ..outbound = true
        ..oldSignalEndpoint = true;
      await calls.inviteUser('3' * 64, _address, '对方');
      api.phase = 'connecting';
      await calls.tick();
      await calls.tick();
      expect(
        api.signalQueries.map((query) => query['include_ice_restart_requests']),
        [true, null, null],
      );
      expect(calls.call, isNotNull);
    },
  );

  test(
    'lost restart receipt is resolved by its original operation ID',
    () async {
      api.outbound = true;
      await calls.inviteUser('3' * 64, _address, '对方');
      api.phase = 'connecting';
      await calls.tick();
      api
        ..restartSignal = true
        ..loseRestartReceipt = true;
      await calls.tick();
      expect(api.restartOperation, isNotEmpty);
      expect(api.resolvedOperation, api.restartOperation);
      expect(
        api.actions.where((action) => action == 'ice_restart'),
        hasLength(1),
      );
      expect(calls.call?.generation, 1);
    },
  );

  test('ICE keeps TURN group order and honours explicit public switches', () {
    Map<String, dynamic> turn(String source) => {
      'source': source,
      'urls': ['turn:$source.example.test'],
      'username': 'username',
      'credential': 'fixture',
    };
    final configuration = VoiceIceConfiguration({
      'stun_urls': [],
      'public_stun_enabled': false,
      'public_turn_enabled': false,
      'turn_servers': [turn('public'), turn('managed'), turn('paired')],
      'turn': turn('legacy'),
    }, time);
    final servers = configuration.peer['iceServers'] as List;
    expect(servers.map((entry) => (entry as Map)['urls']), [
      ['turn:managed.example.test'],
      ['turn:paired.example.test'],
    ]);
    expect(configuration.includesPublicTurn, false);
    final legacy = VoiceIceConfiguration({'stun_urls': [], 'turn': null}, time);
    expect(
      ((legacy.peer['iceServers'] as List).single as Map)['urls'],
      contains('stun:stun.miwifi.com:3478'),
    );
  });

  for (final reopenWhilePending in [false, true]) {
    test(
      'listen-only and reopen with capture pending: $reopenWhilePending',
      () async {
        await calls.tick();
        await calls.accept();
        await calls.tick();
        expect(calls.micUnavailable, isTrue);

        final capture = Completer<bool>();
        audio.pendingCapture = capture;
        final retry = calls.retryMicrophone();
        expect(audio.captureRequests, 2);
        calls.listenOnly();
        expect(calls.micUnavailable, isFalse);
        expect(calls.muted, isTrue);
        expect(audio.muted, isTrue);

        if (reopenWhilePending) calls.toggleMute();
        capture.complete(true);
        await retry;
        await Future<void>.delayed(Duration.zero);
        expect(audio.enabledOnCapture, reopenWhilePending);
        expect(calls.muted, !reopenWhilePending);
        expect(audio.trackEnabled, reopenWhilePending);

        if (!reopenWhilePending) {
          calls.toggleMute();
          await Future<void>.delayed(Duration.zero);
        }
        expect(calls.muted, isFalse);
        expect(calls.micUnavailable, isFalse);
        expect(audio.trackEnabled, isTrue);
        expect(audio.captureRequests, 2);
      },
    );
  }

  test(
    'a stale ICE candidate is sent again with the current state version',
    () async {
      await calls.tick();
      await calls.accept();
      api.staleCandidate = true;
      await calls.tick();
      expect(api.candidateRequests.map((value) => value['candidate']), [
        'local-ice',
        'local-ice',
      ]);
      expect(api.candidateRequests.map((value) => value['state_version']), [
        2,
        3,
      ]);
      await calls.tick();
      expect(api.candidateRequests, hasLength(2));
    },
  );

  test(
    'invite joins foreground heartbeat and reuses its ID after stale',
    () async {
      api.outbound = true;
      api.staleLocalInvite = true;
      final endpoint = _HeartbeatApi();
      final heartbeat = HeartbeatController(
        auth: AuthService(api: endpoint, session: session),
      );
      addTearDown(heartbeat.dispose);
      final caller = VoiceCallController(
        session: session,
        api: api,
        heartbeat: heartbeat,
        peerName: (_, _) async => '对方',
        clock: () => time,
      );
      addTearDown(caller.dispose);
      heartbeat.invalidate();
      final resumed = heartbeat.beatNow();
      final dial = caller.inviteUser('3' * 64, _address, '对方');
      expect(endpoint.receipts, hasLength(1));
      expect(api.invites, isEmpty);
      endpoint.receipts.first.complete();
      expect(await resumed, HeartbeatResult.confirmed);
      await Future<void>.delayed(Duration.zero);
      expect(endpoint.receipts, hasLength(2));
      expect(api.invites, hasLength(1));
      endpoint.receipts.last.complete();
      await dial;
      expect(api.invites, hasLength(2));
      expect(api.invites.last, api.invites.first);
      expect(caller.call?.state, VoiceCallState.ringing);
    },
  );

  for (final failure in [
    const AuthFailure(status: 401, code: 'unauthenticated', message: 'expired'),
    const AuthFailure(
      status: 503,
      code: 'upstream_timeout',
      message: 'timeout',
    ),
  ]) {
    test(
      'local heartbeat ${failure.status} never attempts an invite',
      () async {
        final endpoint = _HeartbeatApi();
        final heartbeat = HeartbeatController(
          auth: AuthService(api: endpoint, session: session),
        );
        addTearDown(heartbeat.dispose);
        final caller = VoiceCallController(
          session: session,
          api: api,
          heartbeat: heartbeat,
          peerName: (_, _) async => '对方',
          clock: () => time,
        );
        addTearDown(caller.dispose);
        final dial = caller.inviteUser('3' * 64, _address, '对方');
        endpoint.receipts.single.completeError(failure);
        await dial;
        expect(api.invites, isEmpty);
        expect(
          caller.error,
          contains(failure.status == 401 ? '登录已失效' : '本端连接'),
        );
      },
    );
  }

  test('an explicit reopen receives the pending permission failure', () async {
    await calls.tick();
    await calls.accept();
    await calls.tick();

    final capture = Completer<bool>();
    audio.pendingCapture = capture;
    final retry = calls.retryMicrophone();
    calls.listenOnly();
    calls.toggleMute();
    capture.complete(false);
    await retry;
    await Future<void>.delayed(Duration.zero);
    expect(calls.micUnavailable, isTrue);
    expect(calls.muted, isTrue);
    expect(audio.trackEnabled, isNull);

    audio.permission = true;
    await calls.retryMicrophone();
    expect(calls.micUnavailable, isFalse);
    expect(calls.muted, isFalse);
    expect(audio.trackEnabled, isTrue);
  });

  test('speaker and device changes apply in click order', () async {
    await calls.tick();
    await calls.accept();
    await calls.tick();
    final routeGate = Completer<void>();
    audio.routeGate = routeGate;
    final speakerOn = calls.toggleSpeaker();
    final speakerOff = calls.toggleSpeaker();
    final select = calls.select((id: 'headset', name: 'Headset', input: false));
    await Future<void>.delayed(Duration.zero);
    final firstChanges = List.of(audio.routeChanges);
    routeGate.complete();
    await Future.wait([speakerOn, speakerOff, select]);
    expect(firstChanges, ['speaker:true']);
    expect(audio.routeChanges, ['speaker:true', 'speaker:false', 'headset']);
    expect(calls.speaker, isFalse);
    expect(calls.deviceSummary, contains('Headset'));
  });

  for (final size in [
    const Size(1280, 801),
    const Size(704, 420),
    const Size(704, 340),
    const Size(704, 312),
    const Size(704, 260),
    const Size(704, 256),
    const Size(704, 224),
    const Size(704, 212),
    const Size(390, 845),
  ]) {
    testWidgets('ring, collapse and expand at $size with 2x text', (
      tester,
    ) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final focus = FocusNode();
      addTearDown(focus.dispose);
      final navigator = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: navigator,
          theme: buildAppTheme(),
          home: Scaffold(body: TextField(focusNode: focus, autofocus: true)),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: const TextScaler.linear(2)),
            child: VoiceCallLayer(
              calls: calls,
              navigator: navigator,
              child: child!,
            ),
          ),
        ),
      );
      await tester.pump();
      await calls.tick();
      await tester.pumpAndSettle();
      expect(find.text('接听'), findsOneWidget);
      if (size.width > 700) {
        expect(focus.hasFocus, true);
      } else {
        final sheet = tester.getSize(find.byKey(const Key('voice-ringing')));
        expect(
          sheet.height,
          inInclusiveRange(size.height * .47, size.height * .62),
        );
      }
      api.loseAcceptReceipt = true;
      final acceptButton = find.ancestor(
        of: find.text('接听'),
        matching: find.byWidgetPredicate((widget) => widget is FilledButton),
      );
      await tester.tap(find.text('接听'));
      await tester.pumpAndSettle();
      expect(api.actions, ['accept']);
      expect(calls.call?.state, VoiceCallState.ringing);
      expect(tester.widget<FilledButton>(acceptButton).onPressed, isNull);
      time = time.add(const Duration(seconds: 1));
      await calls.tick();
      await tester.pumpAndSettle();
      expect(api.acceptRequests, hasLength(1));
      expect(calls.call?.state, VoiceCallState.active);
      expect(
        calls.micUnavailable,
        true,
        reason: '${api.actions} ${calls.error}',
      );
      expect(find.textContaining('未获授权'), findsOneWidget);
      final panel = find.byKey(const Key('voice-expanded'));
      expect(panel, findsOneWidget);
      expect(find.text('视频 · 待上线'), findsNothing);
      final compact = size.height <= 224;
      Finder control(String name) => compact
          ? find.byWidgetPredicate(
              (widget) => widget is IconButton && widget.tooltip == name,
            )
          : find.text(name);
      expect(control('挂断').hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull, reason: 'before opening devices');
      final devices = control('音频设备');
      final dialog = find.byKey(const Key('voice-inline-devices'));
      await tester.ensureVisible(devices);
      await tester.tap(devices);
      if (size.width == 1280) {
        await tester.pump();
        await tester.pump(AppMotion.local ~/ 2);
        final transition = find.byKey(
          const Key('voice-inline-device-transition'),
        );
        final opening = tester.getSize(transition).height;
        await tester.tap(devices);
        await tester.pump();
        await tester.pump(AppMotion.popoverExit ~/ 4);
        final closing = tester.getSize(transition).height;
        expect(closing, inExclusiveRange(0, opening));
        await tester.tap(devices);
      }
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: 'after opening devices');
      expect(control('挂断').hitTestable(), findsOneWidget);
      if (size.width == 704 && size.height >= 312) {
        expect(find.text('输入 · Microphone').hitTestable(), findsOneWidget);
      }
      await tester.ensureVisible(find.text('输出 · Headset'));
      expect(find.text('输出 · Headset').hitTestable(), findsOneWidget);
      if (size.width == 1280) {
        final duration = find.descendant(of: panel, matching: find.text('通话中'));
        expect(duration.hitTestable(), findsOneWidget);
        expect(
          tester.getRect(duration).bottom,
          lessThan(tester.getRect(devices).top),
        );
      }
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(find.byType(AlertDialog), findsNothing);
      expect(
        ModalRoute.of(tester.element(dialog)),
        same(ModalRoute.of(tester.element(panel))),
      );
      final focusedRoute = ModalRoute.of(
        FocusManager.instance.primaryFocus!.context!,
      );
      expect(focusedRoute?.isCurrent, isTrue);
      expect(dialog, findsOneWidget);
      if (size.width == 1280) {
        final picker = tester.element(dialog);
        for (final viewport in [
          const Size(704, 312),
          Size(690, size.height),
          size,
        ]) {
          tester.view.physicalSize = viewport;
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
          expect(control('挂断').hitTestable(), findsOneWidget);
          await tester.ensureVisible(find.text('输出 · Headset'));
          expect(find.text('输出 · Headset').hitTestable(), findsOneWidget);
          expect(tester.element(dialog), same(picker));
          expect(
            ModalRoute.of(FocusManager.instance.primaryFocus!.context!),
            same(focusedRoute),
          );
        }
      }
      if (size.width >= 700) {
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      } else {
        await tester.binding.handlePopRoute();
      }
      await tester.pumpAndSettle();
      expect(dialog, findsNothing);
      expect(panel, findsOneWidget);
      final trigger = compact
          ? devices
          : find.ancestor(of: devices, matching: find.byType(OutlinedButton));
      final triggerWidget = tester.widget(trigger);
      final restoredFocus = triggerWidget is IconButton
          ? triggerWidget.focusNode
          : (triggerWidget as OutlinedButton).focusNode;
      expect(restoredFocus?.hasFocus, isTrue);
      await tester.ensureVisible(control('扬声器'));
      await tester.tap(control('扬声器'));
      await tester.pumpAndSettle();
      expect(find.text('输入 · Microphone'), findsNothing);
      if (size.width == 1280) {
        tester.view.physicalSize = Size(690, size.height);
        await tester.pumpAndSettle();
      }
      await tester.ensureVisible(find.text('输出 · Headset'));
      await tester.tap(
        find.widgetWithText(ListTile, '输出 · Headset').hitTestable(),
      );
      await tester.pumpAndSettle();
      expect(dialog, findsNothing);
      expect(audio.routeChanges, ['headset']);
      final speaker = compact
          ? control('扬声器')
          : find.ancestor(
              of: control('扬声器'),
              matching: find.byType(OutlinedButton),
            );
      expect(switch (tester.widget(speaker)) {
        final IconButton button => button.focusNode?.hasFocus,
        final OutlinedButton button => button.focusNode?.hasFocus,
        _ => false,
      }, isTrue);
      if (size.width == 1280) {
        tester.view.physicalSize = size;
        await tester.pumpAndSettle();
      }
      if (size.width >= 700) {
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      } else {
        await tester.binding.handlePopRoute();
      }
      await tester.pumpAndSettle();
      expect(find.byType(VoiceCallStrip), findsOneWidget);
      await tester.tap(find.byTooltip('展开通话'));
      await tester.pumpAndSettle();
      expect(find.byType(VoiceCallStrip), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('records align to direction and redial on one tap', (
    tester,
  ) async {
    var redials = 0;
    VoiceCallRecord record(String direction) => VoiceCallRecord.fromJson({
      'call_id': '4' * 32,
      'caller': voicePeerJson(_peer),
      'callee': voicePeerJson(_self),
      'direction': direction,
      'reason': 'completed',
      'duration_seconds': 204,
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Column(
            children: [
              VoiceRecordBubble(
                record: record('outgoing'),
                time: '14:04',
                onCall: () => redials++,
              ),
              VoiceRecordBubble(
                record: record('incoming'),
                time: '14:05',
                onCall: () => redials++,
              ),
            ],
          ),
        ),
      ),
    );
    final outbound = find.text('呼出 · 已接通');
    final inbound = find.text('呼入 · 已接通');
    expect(
      tester.getCenter(outbound).dx,
      greaterThan(tester.getCenter(inbound).dx),
    );
    await tester.tap(inbound);
    expect(redials, 1);
    expect(find.text('03:24'), findsNWidgets(2));
  });
}

class _HeartbeatApi extends AuthApiClient {
  _HeartbeatApi() : super(baseUri: Uri.parse('http://127.0.0.1'));
  final receipts = <Completer<void>>[];

  @override
  Future<void> heartbeat(String token) {
    final receipt = Completer<void>();
    receipts.add(receipt);
    return receipt.future;
  }
}

class _Api extends ChatApiClient {
  _Api() : super(baseUri: Uri.parse('http://127.0.0.1'));

  String callId = '4' * 32;
  Future<Map<String, dynamic>> Function(Map<String, dynamic>)? readStatus;
  String phase = 'ringing';
  bool selected = true;
  bool offline = false;
  bool outbound = false;
  bool turn = false;
  bool loseFirstInviteResponse = false;
  bool staleLocalInvite = false;
  int generation = 0;
  bool restartSignal = false;
  bool oldSignalEndpoint = false;
  bool lookupAvailable = false;
  bool loseAcceptReceipt = false;
  bool blockAccept = false;
  bool staleAccept = false;
  bool staleCandidate = false;
  final candidateRequests = <Map<String, dynamic>>[];
  bool deferCallChanges = false;
  int leaseSeconds = 45;
  String? acceptOperation;
  Future<void> Function()? beforeAcceptLookup;
  final acceptRequests = <Map<String, dynamic>>[];
  bool loseRestartReceipt = false;
  String? restartOperation;
  String? resolvedOperation;
  final signalQueries = <Map<String, dynamic>>[];
  final actions = <String>[];
  final invites = <Map<String, dynamic>>[];

  Map<String, dynamic> _state() => {
    'call_id': callId,
    'caller': voicePeerJson(outbound ? _self : _peer),
    'callee': voicePeerJson(outbound ? _peer : _self),
    'peer_user_id': '3' * 64,
    'peer_origin': {
      'instance_id': _peer.instanceId,
      'domain': 'long.example.test',
    },
    'state': phase,
    'state_version':
        (switch (phase) {
          'ringing' => 1,
          'connecting' => 2,
          _ => 3,
        }) +
        generation * 3,
    'ice_generation': generation,
    'expires_at': _now.millisecondsSinceEpoch ~/ 1000 + leaseSeconds,
    'selected': (outbound || phase != 'ringing') && selected,
    'accepted_here': !outbound && phase != 'ringing' && selected,
    'connected_at': phase == 'active'
        ? _now.millisecondsSinceEpoch / 1000
        : null,
  };

  @override
  Future<MessagePage> conversationHistory({
    required String token,
    required ConversationRef conversation,
    int? afterPosition = 0,
    int? beforePosition,
    int limit = 50,
  }) async => const MessagePage(items: [], nextPosition: 0, hasMore: false);

  @override
  Future<ServerEventPage> events({
    required String token,
    int afterEventId = 0,
    int limit = 100,
    bool includeGroups = false,
    bool includeCalls = false,
    bool includeFederation = false,
    bool includeNoticeChanges = false,
  }) async {
    final eventId = acceptOperation == null || deferCallChanges ? 1 : 2;
    return ServerEventPage(
      nextEventId: eventId,
      hasMore: false,
      items: afterEventId < eventId
          ? [
              ServerEvent.fromJson({
                'type': !outbound && phase == 'ringing'
                    ? 'call.incoming'
                    : 'call.changed',
                'event_id': eventId,
                'occurred_at': _now.toIso8601String(),
                'call': _state(),
                'conversation': _address.toJson(),
                'peer_account': null,
              }),
            ]
          : [],
    );
  }

  @override
  Future<Map<String, dynamic>> voiceRequest(
    String token,
    String action,
    Map<String, dynamic> body,
  ) async {
    if (offline) {
      throw const AuthFailure(
        status: 503,
        code: 'upstream_unavailable',
        message: 'offline',
      );
    }
    switch (action) {
      case 'status':
        final read = readStatus;
        if (read != null) return read(body);
        return _state();
      case 'signals':
        signalQueries.add(Map.of(body));
        final extended = body['include_ice_restart_requests'] == true;
        if (extended && oldSignalEndpoint) {
          throw const AuthFailure(
            status: 422,
            code: 'validation_error',
            message: 'unsupported option',
          );
        }
        if (extended && restartSignal && body['after_cursor'] == 2) {
          return {
            'call': _state(),
            'items': [
              {
                'cursor': 3,
                'kind': 'ice_restart_request',
                'ice_generation': generation,
              },
            ],
            'next_cursor': 3,
          };
        }
        return {
          'call': _state(),
          'items': body['after_cursor'] == 0
              ? [
                  {
                    'cursor': 1,
                    'kind': 'candidate',
                    'ice_generation': generation,
                    'candidate': 'remote-ice',
                  },
                  {
                    'cursor': 2,
                    'kind': outbound ? 'answer' : 'offer',
                    'ice_generation': generation,
                    'sdp': 'audio-offer',
                  },
                ]
              : [],
          'next_cursor': 2,
        };
      case 'ice':
        return {
          'stun_urls': ['stun:192.0.2.1'],
          'turn': turn
              ? {
                  'urls': ['turn:192.0.2.2'],
                  'username': 'short-lived',
                  'credential': 'test-value',
                  'refresh_at': _now.millisecondsSinceEpoch / 1000 + 1,
                }
              : null,
        };
      case 'control':
        final verb = body['action'] as String;
        actions.add(verb);
        const stale = AuthFailure(
          status: 409,
          code: 'call_stale',
          message: 'stale call version',
        );
        switch (verb) {
          case 'accept':
            acceptRequests.add(Map.of(body));
            if (staleAccept) throw stale;
            if (blockAccept) throw upstreamUnavailable;
            if (acceptOperation == null) {
              phase = 'connecting';
              acceptOperation = body['operation_id'] as String;
            }
            if (loseAcceptReceipt) throw upstreamUnavailable;
          case 'reject':
            if (body['state_version'] != _state()['state_version']) {
              throw stale;
            }
            phase = 'ended';
          case 'candidate':
            candidateRequests.add(Map.of(body));
            if (staleCandidate) {
              staleCandidate = false;
              phase = 'active';
              throw stale;
            }
          case 'hangup':
            phase = 'ended';
          case 'renew':
            if (body['media_connected'] == true) phase = 'active';
          case 'ice_restart':
            generation++;
            phase = 'connecting';
            restartOperation = body['operation_id'] as String;
            if (loseRestartReceipt) throw upstreamUnavailable;
        }
        return {'call': _state()};
      case 'operation':
        resolvedOperation = body['operation_id'] as String;
        if (resolvedOperation == acceptRequests.lastOrNull?['operation_id']) {
          await beforeAcceptLookup?.call();
          if (!lookupAvailable) throw upstreamUnavailable;
        }
        if (resolvedOperation == acceptOperation) {
          return {'call': _state()};
        }
        if (resolvedOperation != restartOperation) {
          throw const AuthFailure(
            status: 404,
            code: 'call_operation_not_found',
            message: '操作未找到',
          );
        }
        return {'call': _state()};
      case 'invite':
      case 'invite-user':
        actions.add(action);
        invites.add(Map.of(body));
        if (staleLocalInvite) {
          staleLocalInvite = false;
          throw const AuthFailure(
            status: 409,
            code: 'call_local_heartbeat_stale',
            message: 'stale local session',
          );
        }
        if (loseFirstInviteResponse && invites.length == 1) {
          throw const AuthFailure(
            status: 503,
            code: 'network_error',
            message: 'lost invite response',
          );
        }
        return {
          'call': _state(),
          'operation_id': body['operation_id'],
          'collision': !outbound || !selected || phase == 'active',
        };
      default:
        throw StateError('Unexpected voice action: $action');
    }
  }
}

class _Audio implements VoiceMedia {
  final remote = <String>[];
  final routeChanges = <String>[];
  bool muted = false;
  bool closed = false;
  bool permission = false;
  bool? trackEnabled;
  bool? enabledOnCapture;
  int captureRequests = 0;
  Completer<bool>? pendingCapture;
  Completer<void>? routeGate;
  Future<bool>? _capture;

  @override
  VoiceMediaState state = VoiceMediaState.connected;
  @override
  bool get microphoneAvailable => trackEnabled != null;
  @override
  bool get canSwitchSpeaker => routeGate != null;
  @override
  Future<bool> openMicrophone() async {
    if (microphoneAvailable) return true;
    return _capture ??= _openTrack().whenComplete(() => _capture = null);
  }

  Future<bool> _openTrack() async {
    captureRequests++;
    final pending = pendingCapture;
    pendingCapture = null;
    if (!(pending == null ? permission : await pending.future)) return false;
    enabledOnCapture = trackEnabled = !muted;
    return true;
  }

  @override
  void mute(bool muted) {
    this.muted = muted;
    if (trackEnabled != null) trackEnabled = !muted;
  }

  @override
  Future<String> describe({required bool offer}) async =>
      offer ? 'offer' : 'answer';
  @override
  Future<void> remoteCandidate(Map<String, dynamic> signal) async =>
      remote.add(signal['candidate'] as String);
  @override
  Future<void> remoteDescription(String type, String sdp) async =>
      remote.add(type);
  @override
  Future<List<VoiceDevice>> devices() async => [
    (id: 'mic', name: 'Microphone', input: true),
    (id: 'headset', name: 'Headset', input: false),
  ];
  @override
  Future<void> select(VoiceDevice device) async {
    routeChanges.add(device.id);
    await routeGate?.future;
  }

  @override
  Future<void> speaker(bool enabled) async {
    routeChanges.add('speaker:$enabled');
    await routeGate?.future;
  }

  @override
  Future<VoiceNetwork> network() async => (relay: true, weak: false);
  @override
  Future<void> close() async {
    closed = true;
  }
}
