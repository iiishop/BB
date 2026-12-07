import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';

import '../models/auth_models.dart';
import '../models/chat_models.dart' show TextPart;
import '../models/conversation_models.dart';
import '../models/voice_call.dart';
import 'auth_session.dart';
import 'heartbeat_controller.dart';
import 'chat_api_client.dart';
import 'client_identity.dart';
import 'voice_media.dart';
import 'webrtc_peer.dart';

typedef VoiceCallDiagnostic = ({
  Duration elapsed,
  int generation,
  String event,
  int? status,
  Duration? requestTime,
  int host,
  int srflx,
  int relay,
});

/// One local call and media owner for the signed-in application. Routes and
/// windows only present this state. The headless Dart process never creates it.
class VoiceCallController extends ChangeNotifier {
  VoiceCallController({
    required this.session,
    required this.api,
    required this.peerName,
    this.openMedia = WebRtcVoiceMedia.open,
    this.onCallEvent,
    this.externalEventReplay = false,
    this.heartbeat,
    DateTime Function()? clock,
  }) : _now = clock ?? DateTime.now {
    session.addIdentityListener(_identityChanged);
  }

  final AuthSession session;
  final ChatApiClient api;
  final Future<String> Function(String token, String userId) peerName;
  final OpenVoiceMedia openMedia;
  final DateTime Function() _now;
  final void Function(ServerEvent)? onCallEvent;
  final bool externalEventReplay;
  final HeartbeatController? heartbeat;
  final _dismissed = <String, num>{};
  Timer? _ticker;
  _VoiceSession? _active;
  AuthIdentity? _workerIdentity;
  Future<void>? _cleanup;
  Future<void>? _audioRouting;
  int _eventsCursor = 0;
  DateTime _nextEvents = DateTime.fromMillisecondsSinceEpoch(0);
  bool _polling = false;
  bool _disposed = false;
  bool _visible = true;
  bool _inviting = false;
  bool _collapsed = false;
  String? _error;
  static const _initialIceGrace = Duration(seconds: 24);
  static const _disconnectGrace = Duration(seconds: 4);
  static const _signalGrace = Duration(seconds: 12);
  static const _restartResponseGrace = Duration(seconds: 10);
  static const _signalingError = '与服务器的通话信令连接中断，请检查网络后重试';
  static const publicTurnNotice =
      '内置免费 TURN 不保证可用性、速率与国内连通率，且中继方可见双方连接 IP、通话时长与流量元信息；移动数据稳定语音建议自建 TURN';
  final _diagnostics = Queue<VoiceCallDiagnostic>();
  List<VoiceCallDiagnostic> get diagnostics => List.unmodifiable(_diagnostics);
  bool get publicTurnAvailable => _active?.ice?.includesPublicTurn ?? false;

  void _trace(
    _VoiceSession owner,
    String event, {
    int? status,
    Duration? time,
  }) {
    _diagnostics.add((
      elapsed: owner.timeline.elapsed,
      generation: owner.status.generation,
      event: event,
      status: status,
      requestTime: time,
      host: owner.candidateTypes['host'] ?? 0,
      srflx: owner.candidateTypes['srflx'] ?? 0,
      relay: owner.candidateTypes['relay'] ?? 0,
    ));
    if (_diagnostics.length > 100) _diagnostics.removeFirst();
  }

  VoiceCall? get call => _active?.status;
  ConversationRef? get conversation => _active?.conversation;
  String get name => _active?.name ?? '语音通话';
  bool get incoming => _active?.incoming ?? false;
  bool get inviting => _inviting;
  bool get answering => _active?.accepting ?? false;
  String? get recentMessage => _active?.recentMessage;
  String get deviceSummary {
    final owner = _active;
    return '输入 ${owner?.inputName ?? '系统默认'} · 输出 ${owner?.outputName ?? '系统默认'}';
  }

  bool get collapsed => _collapsed;
  bool get audioReady => _active?.media != null;
  bool get isListenOnly => _active?.listenOnly ?? false;
  bool get routingAudio => (_active?.routingChanges ?? 0) > 0;

  String? get error => _error;
  bool get muted => (_active?.muted ?? false) || (_active?.listenOnly ?? false);
  bool get speaker => _active?.speaker ?? false;
  bool get canSwitchSpeaker => _active?.media?.canSwitchSpeaker ?? false;
  bool get micUnavailable => _active?.micUnavailable ?? false;
  bool get relay => _active?.network.relay ?? false;
  bool get weak =>
      (_active?.network.weak ?? false) ||
      _active?.media?.state == VoiceMediaState.disconnected;
  bool get encrypted => _active?.media?.state == VoiceMediaState.connected;
  int get durationSeconds {
    final started = call?.connectedAt;
    if (started == null) return 0;
    return ((_now().millisecondsSinceEpoch / 1000 - started).floor()).clamp(
      0,
      999999,
    );
  }

  void start() {
    _ticker ??= Timer.periodic(const Duration(milliseconds: 350), (_) {
      unawaited(tick());
    });
  }

  void _identityChanged() {
    _workerIdentity = null;
    _eventsCursor = 0;
    _nextEvents = DateTime.fromMillisecondsSinceEpoch(0);
    _inviting = false;
    _dismissed.clear();
    _diagnostics.clear();
    _error = null;
    _release();
  }

  void setVisible(bool visible) {
    _visible = visible;
    final current = _active;
    if (!visible &&
        current != null &&
        (current.incoming || current.status.state != VoiceCallState.active) &&
        !encrypted) {
      if (current.status.state == VoiceCallState.ringing &&
          current.incoming &&
          !current.accepting) {
        // Ringing is foreground-only. An unhandled invitation can still reach
        // another device or be shown on return while its lease remains valid.
        if (!externalEventReplay) {
          _release();
          _eventsCursor = 0;
        }
      } else {
        unawaited(end());
      }
    }
    if (visible) unawaited(tick());
  }

  void setCollapsed(bool collapsed) {
    if (_active == null || !_active!.status.selected) return;
    _collapsed = collapsed;
    notifyListeners();
  }

  void dismissError() {
    _error = null;
    notifyListeners();
  }

  bool _owns(_VoiceSession value) =>
      !_disposed &&
      identical(_active, value) &&
      session.isCurrent(value.identity);

  bool _ownsMedia(_VoiceSession owner, VoiceMedia media) =>
      _owns(owner) && identical(owner.media, media);

  Future<void> inviteUser(
    String userId,
    ConversationRef? address,
    String label, {
    String? recentMessage,
  }) => _invite(
    'invite-user',
    {'user_id': userId},
    address,
    label,
    recentMessage: recentMessage,
  );

  Future<void> redial(
    VoiceCallRecord record,
    ConversationRef? address,
    String label,
  ) => _invite('invite', {'peer': voicePeerJson(record.peer)}, address, label);

  Future<void> _invite(
    String action,
    Map<String, dynamic> target,
    ConversationRef? address,
    String label, {
    String? recentMessage,
  }) async {
    final identity = session.identity;
    if (_disposed ||
        !_visible ||
        identity == null ||
        _inviting ||
        _active != null) {
      return;
    }
    _inviting = true;
    _error = null;
    notifyListeners();
    try {
      if (!await _confirmLocalPresence(identity)) return;
      if (_disposed ||
          !session.isCurrent(identity) ||
          !_visible ||
          _active != null) {
        return;
      }
      final operationId = newOwnerKey();
      final payload = {
        ...target,
        'protocol': 'bb-audio-v1',
        'operation_id': operationId,
      };
      Future<Map<String, dynamic>> submit() async {
        try {
          return await api.voiceRequest(identity.token, action, payload);
        } on AuthFailure catch (failure) {
          if (!_uncertain(failure) || !session.isCurrent(identity)) rethrow;
          return api.voiceRequest(identity.token, action, payload);
        }
      }

      Map<String, dynamic> result;
      try {
        result = await submit();
      } on AuthFailure catch (failure) {
        if (failure.code != 'call_local_heartbeat_stale' || heartbeat == null) {
          rethrow;
        }
        if (!await _confirmLocalPresence(identity, force: true) ||
            _disposed ||
            !session.isCurrent(identity) ||
            !_visible ||
            _active != null) {
          return;
        }
        result = await submit();
      }
      if (_disposed || !session.isCurrent(identity)) return;
      final state = _result(result);
      if (state.ended) return;
      // A replay can return an already accepted call created by this operation.
      final canStart =
          state.state == VoiceCallState.ringing ||
          (state.state == VoiceCallState.connecting &&
              result['collision'] == false);
      if (state.selected &&
          _active == null &&
          canStart &&
          state.validAt(_now())) {
        _active = _VoiceSession(
          identity,
          state,
          state.callee,
          false,
          address,
          label,
        )..recentMessage = recentMessage;
        if (!_visible) unawaited(end());
      } else if (_active?.status.id != state.id) {
        // The account might have called from another device. Only a validated
        // incoming event can identify this device as an eligible callee.
        _nextEvents = DateTime.fromMillisecondsSinceEpoch(0);
      }
    } catch (failure) {
      if (!_disposed && session.isCurrent(identity)) {
        _error = _feedback(failure);
      }
    } finally {
      if (!_disposed && session.isCurrent(identity)) {
        _inviting = false;
        notifyListeners();
      }
    }
  }

  Future<bool> _confirmLocalPresence(
    AuthIdentity identity, {
    bool force = false,
  }) async {
    final controller = heartbeat;
    if (controller == null) return true;
    final result = await controller.confirm(identity, force: force);
    if (_disposed || !session.isCurrent(identity)) return false;
    if (result == HeartbeatResult.confirmed) return true;
    _error = result == HeartbeatResult.unauthorized
        ? '登录已失效'
        : '本端连接暂时无法确认，请检查网络后重试';
    return false;
  }

  Future<void> tick() async {
    final identity = session.identity;
    if (_disposed || identity == null) return;
    // A slow HTTP response must not extend the local media lease.
    final current = _active;
    if (current != null) _expireLocalCall(current);
    if (_polling) return;
    _polling = true;
    // Capture the call before each polling operation so a late failure cannot
    // release a replacement call under the same login.
    var requestOwner = _active;
    try {
      if (!identity.sameAs(_workerIdentity)) {
        _workerIdentity = identity;
        _eventsCursor = 0;
      }
      if (!externalEventReplay && _visible && !_now().isBefore(_nextEvents)) {
        _nextEvents = _now().add(const Duration(seconds: 1));
        try {
          await _replay(identity);
        } on AuthFailure catch (failure) {
          if (!_uncertain(failure)) rethrow;
          _nextEvents = _now().add(const Duration(seconds: 3));
        }
        if (_disposed || !session.isCurrent(identity)) return;
      }
      final owner = _active;
      requestOwner = owner;
      if (owner != null && _owns(owner)) {
        if (_expireLocalCall(owner) || owner.acceptInFlight) return;
        final retry = owner.retrySignalAt;
        if (retry != null && _now().isBefore(retry)) return;
        if (owner.accepting) {
          await _attemptAccept(owner, retry: true);
          return;
        }
        if (owner.status.state == VoiceCallState.ringing) {
          _apply(owner, await _read(owner));
        } else {
          await _exchange(owner);
        }
        if (_owns(owner) && !owner.accepting) {
          owner.networkFailureAt = null;
          owner.retrySignalAt = null;
          final second = durationSeconds;
          if (second != owner.presentedSecond ||
              owner.presentedPhase != owner.status.state) {
            owner.presentedSecond = second;
            owner.presentedPhase = owner.status.state;
            notifyListeners();
          }
        }
      }
    } catch (failure) {
      if (_disposed || !session.isCurrent(identity)) return;
      final owner = requestOwner;
      if (owner != null) {
        if (!_owns(owner)) return;
        if (failure is AuthFailure && failure.code == 'call_stale') return;
        if (!_retrySignaling(owner, failure)) _failSignaling(owner, failure);
      } else if (_active == null) {
        _nextEvents = _now().add(const Duration(seconds: 3));
      }
    } finally {
      _polling = false;
    }
  }

  Future<void> recoverRinging(AuthIdentity identity) => _replay(identity);

  Future<void> _replay(AuthIdentity identity) async {
    final now = _now();
    _dismissed.removeWhere(
      (_, expires) => expires * 1000 <= now.millisecondsSinceEpoch,
    );
    bool more;
    do {
      final page = await api.events(
        token: identity.token,
        afterEventId: _eventsCursor,
        limit: 500,
        includeCalls: true,
      );
      if (_disposed || !_visible || !session.isCurrent(identity)) return;
      if (page.nextEventId < _eventsCursor ||
          (page.hasMore && page.nextEventId == _eventsCursor)) {
        throw upstreamMalformed;
      }
      _eventsCursor = page.nextEventId;
      more = page.hasMore;
      for (final event in page.items) {
        applyEvent(identity, event);
      }
    } while (more);
  }

  void applyEvent(AuthIdentity identity, ServerEvent event) {
    if (_disposed || !session.isCurrent(identity)) return;
    _dismissed.removeWhere(
      (_, expires) => expires * 1000 <= _now().millisecondsSinceEpoch,
    );
    final found = event.call;
    if (found == null) return;
    onCallEvent?.call(event);
    final current = _active;
    if (current?.status.id == found.id) {
      current!.conversation = event.conversation;
      _apply(current, found);
      return;
    }
    if (event.type != 'call.incoming' ||
        found.state != VoiceCallState.ringing ||
        !found.validAt(_now()) ||
        _dismissed.containsKey(found.id)) {
      return;
    }
    final ring = _VoiceSession(
      identity,
      found,
      found.caller,
      true,
      event.conversation,
      event.voiceAddress?.peerAccount ?? '语音来电',
    );
    if (current != null) {
      _dismissed[found.id] = found.expiresAt;
      unawaited(_finishRemote(ring, 'busy'));
      return;
    }
    _active = ring;
    _error = null;
    notifyListeners();
    unawaited(_loadName(ring));
  }

  Future<void> _loadName(_VoiceSession owner) async {
    try {
      final value = await peerName(
        owner.identity.token,
        owner.status.peerUserId,
      );
      if (_owns(owner)) {
        owner.name = value;
        notifyListeners();
      }
    } catch (_) {
      // Keep the ring actionable when the profile request is unavailable.
    }
  }

  Future<void> _loadRecent(_VoiceSession owner) async {
    final address = owner.conversation;
    if (address == null ||
        owner.recentMessage != null ||
        owner.recentRequested) {
      return;
    }
    owner.recentRequested = true;
    try {
      final page = await api.conversationHistory(
        token: owner.identity.token,
        conversation: address,
        afterPosition: null,
        beforePosition: 9007199254740991,
        limit: 1,
      );
      final message = page.items.firstOrNull;
      if (!_owns(owner) || message == null || message.callRecord != null) {
        return;
      }
      final text = message.parts
          .whereType<TextPart>()
          .map((part) => part.text)
          .join()
          .trim();
      if (text.isEmpty) return;
      owner.recentMessage = text;
      notifyListeners();
    } catch (_) {
      // An empty or unavailable conversation does not prevent a first call.
    }
  }

  static VoiceCall _result(Map<String, dynamic> value) =>
      VoiceCall.fromJson(value['call'] as Map<String, dynamic>);

  Future<Map<String, dynamic>> _request(
    _VoiceSession owner,
    String action,
    Map<String, dynamic> payload,
  ) async {
    final watch = Stopwatch()..start();
    try {
      final reply = await api.voiceRequest(
        owner.identity.token,
        action,
        payload,
      );
      if (session.isCurrent(owner.identity)) {
        _trace(owner, action, status: 200, time: watch.elapsed);
      }
      return reply;
    } on AuthFailure catch (failure) {
      if (session.isCurrent(owner.identity)) {
        _trace(owner, action, status: failure.status, time: watch.elapsed);
      }
      rethrow;
    }
  }

  Future<VoiceCall> _read(_VoiceSession owner) async => VoiceCall.fromJson(
    await _request(owner, 'status', owner.status.lookup(owner.peer)),
  );

  bool _expireLocalCall(_VoiceSession owner) {
    final now = _now();
    final failedAt = owner.networkFailureAt;
    final acceptTimedOut =
        owner.accepting &&
        failedAt != null &&
        now.difference(failedAt) >= _signalGrace;
    if (owner.status.validAt(now) && !acceptTimedOut) return false;
    _dismissed[owner.status.id] = owner.status.expiresAt;
    if (failedAt != null) _error = _signalingError;
    _release();
    return true;
  }

  bool _retrySignaling(_VoiceSession owner, Object failure) {
    if (failure is! AuthFailure || !_uncertain(failure)) return false;
    final now = _now();
    final failedAt = owner.networkFailureAt ??= now;
    if (!owner.status.validAt(now) ||
        now.difference(failedAt) >= _signalGrace) {
      return false;
    }
    owner.retrySignalAt = now.add(const Duration(milliseconds: 650));
    return true;
  }

  void _failSignaling(_VoiceSession owner, Object failure) {
    _error = _feedback(failure);
    _dismissed[owner.status.id] = owner.status.expiresAt;
    _release();
  }

  void _apply(_VoiceSession owner, VoiceCall next) {
    if (!_owns(owner) ||
        next.id != owner.status.id ||
        next.version < owner.status.version ||
        (next.version == owner.status.version &&
            next.expiresAt < owner.status.expiresAt)) {
      return;
    }
    if (owner.accepting && _expireLocalCall(owner)) return;
    owner.status = next;
    final ringing = next.state == VoiceCallState.ringing;
    if (next.ended ||
        !next.validAt(_now()) ||
        (!ringing &&
            (!next.selected || (owner.accepting && !next.acceptedHere)))) {
      _dismissed[next.id] = next.expiresAt;
      _release();
    } else if (owner.accepting && !ringing) {
      _clearAccept(owner);
    }
  }

  static final _candidateKind = RegExp(r'\btyp (host|srflx|relay)\b');
  static bool _uncertain(AuthFailure failure) =>
      failure.status >= 500 || failure.code == 'network_error';

  Future<VoiceCall> _control(
    _VoiceSession owner,
    String action, [
    Map<String, dynamic> data = const {},
  ]) async {
    final payload = owner.pendingControls.putIfAbsent(
      action,
      () => {
        ...owner.status.fence(owner.peer),
        'action': action,
        'operation_id': newOwnerKey(),
        ...data,
      },
    );
    try {
      try {
        final result = _result(await _request(owner, 'control', payload));
        owner.pendingControls.remove(action);
        return result;
      } on AuthFailure catch (failure) {
        if (!_uncertain(failure) || !session.isCurrent(owner.identity)) rethrow;
        final Map<String, dynamic> result;
        try {
          result = await _request(owner, 'operation', {
            'peer': voicePeerJson(owner.peer),
            'operation_id': payload['operation_id'],
          });
        } on AuthFailure catch (lookup) {
          if (lookup.code != 'call_operation_not_found' ||
              !session.isCurrent(owner.identity) ||
              (action == 'accept' &&
                  (!_owns(owner) || _expireLocalCall(owner)))) {
            rethrow;
          }
          final replay = _result(await _request(owner, 'control', payload));
          owner.pendingControls.remove(action);
          return replay;
        }
        owner.pendingControls.remove(action);
        return _result(result);
      }
    } on AuthFailure catch (failure) {
      if (!_uncertain(failure)) owner.pendingControls.remove(action);
      if (failure.code == 'call_stale' && action != 'candidate') {
        return _read(owner);
      }
      rethrow;
    }
  }

  Future<void> accept() async {
    final owner = _active;
    if (owner == null ||
        !owner.incoming ||
        owner.accepting ||
        owner.status.state != VoiceCallState.ringing ||
        _expireLocalCall(owner)) {
      return;
    }
    owner.accepting = true;
    owner.networkFailureAt = null;
    owner.retrySignalAt = null;
    await _attemptAccept(owner);
  }

  Future<void> _attemptAccept(_VoiceSession owner, {bool retry = false}) async {
    if (!_owns(owner)) return;
    owner.acceptInFlight = true;
    try {
      if (!retry) notifyListeners();
      if (!_owns(owner)) return;
      // A stale fence can clear the operation before its status read fails.
      // Reconcile with the authority before permitting another user attempt.
      final value = retry && !owner.pendingControls.containsKey('accept')
          ? await _read(owner)
          : await _control(owner, 'accept');
      if (value.id != owner.status.id) throw upstreamMalformed;
      _apply(owner, value);
      if (_owns(owner)) {
        _clearAccept(owner);
      } else if (value.selected &&
          value.acceptedHere &&
          !value.ended &&
          value.validAt(_now())) {
        owner.status = value;
        await _finishRemote(owner, 'hangup');
      }
    } catch (failure) {
      if (!_owns(owner) || _expireLocalCall(owner)) return;
      if (failure is AuthFailure && _uncertain(failure)) {
        if (!owner.accepting || _retrySignaling(owner, failure)) return;
      }
      _failSignaling(owner, failure);
    } finally {
      owner.acceptInFlight = false;
      if (_owns(owner)) notifyListeners();
    }
  }

  void _clearAccept(_VoiceSession owner) {
    owner.accepting = false;
    owner.pendingControls.remove('accept');
    owner.networkFailureAt = null;
    owner.retrySignalAt = null;
  }

  Future<void> end() async {
    final owner = _active;
    if (owner == null) return;
    final action = owner.status.state == VoiceCallState.ringing
        ? (owner.incoming ? 'reject' : 'cancel')
        : 'hangup';
    _dismissed[owner.status.id] = owner.status.expiresAt;
    _release();
    await _finishRemote(owner, action);
  }

  Future<void> _finishRemote(_VoiceSession owner, String action) async {
    if (!session.isCurrent(owner.identity)) return;
    try {
      final previous = owner.status.version;
      final value = await _control(owner, action);
      if (!value.ended &&
          value.version != previous &&
          value.selected &&
          session.isCurrent(owner.identity)) {
        owner.status = value;
        await _control(owner, 'hangup');
      }
    } catch (_) {
      // The authority lease is the fallback when the server is unreachable.
    }
  }

  Future<void> _exchange(_VoiceSession owner) async {
    final latest = await _read(owner);
    _apply(owner, latest);
    if (!_owns(owner)) return;
    if (owner.media == null || owner.generation != owner.status.generation) {
      await _prepare(owner);
    }
    final media = owner.media;
    if (!_owns(owner) || media == null) return;

    if (!owner.incoming && !owner.localDescription) {
      await _sendDescription(owner, media, offer: true);
    }
    if (!_owns(owner) || owner.generation != owner.status.generation) return;

    final page = await _signals(owner);
    _apply(owner, _result(page));
    if (!_owns(owner) || owner.generation != owner.status.generation) return;
    final nextCursor = page['next_cursor'];
    if (nextCursor is! int || nextCursor < owner.signalCursor) {
      throw upstreamMalformed;
    }
    for (final item in page['items'] as List<dynamic>) {
      final signal = item as Map<String, dynamic>;
      if (!_owns(owner)) return;
      final cursor = signal['cursor'];
      if (signal['ice_generation'] != owner.generation ||
          cursor is! int ||
          cursor <= owner.signalCursor ||
          cursor > nextCursor) {
        throw upstreamMalformed;
      }
      final kind = signal['kind'] as String;
      if (kind == 'ice_restart_request' && !owner.incoming) {
        if (owner.restartsWithoutConnection == 0) {
          await _restartIce(owner, failure: true);
          // The old generation's restart cursor remains replayable until the
          // authority advances the generation and clears it.
          return;
        }
      } else if (kind == 'candidate') {
        if (owner.remoteDescription) {
          await media.remoteCandidate(signal);
        } else {
          owner.remoteCandidates.addLast(signal);
        }
      } else if (kind == 'offer' || kind == 'answer') {
        if (!owner.remoteDescription) {
          await media.remoteDescription(kind, signal['sdp'] as String);
          owner.remoteDescription = true;
        }
        while (owner.remoteCandidates.isNotEmpty && _owns(owner)) {
          await media.remoteCandidate(owner.remoteCandidates.first);
          owner.remoteCandidates.removeFirst();
        }
        if (kind == 'offer' && !owner.localDescription) {
          await _sendDescription(owner, media, offer: false);
          if (!_owns(owner) || owner.generation != owner.status.generation) {
            return;
          }
        }
      } else {
        throw upstreamMalformed;
      }
      owner.signalCursor = cursor;
    }
    owner.signalCursor = nextCursor;
    if (!_owns(owner) || owner.generation != owner.status.generation) return;
    final now = _now();
    final connected =
        media.state == VoiceMediaState.connected &&
        owner.localDescription &&
        owner.remoteDescription;
    final renew =
        !now.isBefore(owner.nextRenew) || (connected && !owner.confirmed);
    // Give the lease priority over candidate bursts after the first exchange.
    if (renew && owner.hasRenewed) await _renew(owner, connected);
    if (!_owns(owner) || owner.generation != owner.status.generation) return;
    for (
      var sent = 0;
      sent < (owner.hasRenewed ? 2 : 1) &&
          owner.localDescription &&
          owner.candidates.isNotEmpty &&
          _owns(owner);
      sent++
    ) {
      final candidate = owner.candidates.first;
      try {
        _apply(owner, await _control(owner, 'candidate', candidate));
      } on AuthFailure catch (failure) {
        if (failure.code != 'call_stale') rethrow;
        _apply(owner, await _read(owner));
        if (!_owns(owner) || owner.generation != owner.status.generation) {
          return;
        }
        // A second stale response leaves this candidate queued for the next tick.
        _apply(owner, await _control(owner, 'candidate', candidate));
      }
      if (!_owns(owner) || owner.generation != owner.status.generation) return;
      owner.candidates.removeFirst();
    }
    if (renew && !owner.hasRenewed && _owns(owner)) {
      await _renew(owner, connected);
    }
    if (!_owns(owner) || owner.generation != owner.status.generation) return;
    if (connected && !now.isBefore(owner.nextStats)) {
      try {
        final previous = owner.network;
        owner.network = await media.network();
        if (_owns(owner) && owner.network != previous) notifyListeners();
      } catch (_) {
        // Stats are presentation-only and cannot terminate the media session.
      }
      owner.nextStats = now.add(const Duration(seconds: 3));
    }
    if (!_owns(owner)) return;
    await _recoverIce(owner, media, connected, now);
  }

  Future<Map<String, dynamic>> _signals(_VoiceSession owner) async {
    final payload = {
      ...owner.status.fence(owner.peer),
      'after_cursor': owner.signalCursor,
    };
    if (owner.incoming || owner.legacySignals) {
      return _request(owner, 'signals', payload);
    }
    try {
      return await _request(owner, 'signals', {
        ...payload,
        'include_ice_restart_requests': true,
      });
    } on AuthFailure catch (failure) {
      if (failure.status != 422 || !_owns(owner)) rethrow;
      owner.legacySignals = true;
      return _request(owner, 'signals', payload);
    }
  }

  Future<void> _renew(_VoiceSession owner, bool connected) async {
    final next = await _control(owner, 'renew', {
      if (connected) 'media_connected': true,
    });
    _apply(owner, next);
    if (!_owns(owner) || owner.generation != owner.status.generation) return;
    owner.confirmed |= connected;
    owner.hasRenewed = true;
    owner.nextRenew = _now().add(const Duration(seconds: 10));
  }

  Future<void> _restartIce(_VoiceSession owner, {required bool failure}) async {
    final generation = owner.status.generation;
    _apply(owner, await _control(owner, 'ice_restart'));
    if (_owns(owner) && owner.status.generation > generation && failure) {
      owner.restartsWithoutConnection++;
    }
  }

  Future<void> _recoverIce(
    _VoiceSession owner,
    VoiceMedia media,
    bool connected,
    DateTime now,
  ) async {
    if (connected) {
      owner.wasConnected = true;
      owner.iceLostAt = null;
      owner.restartsWithoutConnection = 0;
      final refresh = owner.ice?.refreshAt;
      if (!owner.incoming &&
          refresh != null &&
          !now.isBefore(refresh.add(const Duration(seconds: 15)))) {
        await _restartIce(owner, failure: false);
      }
      return;
    }
    final deadline = owner.iceDeadline;
    if (deadline == null) return;
    if (owner.wasConnected &&
        (media.state == VoiceMediaState.disconnected ||
            media.state == VoiceMediaState.failed)) {
      owner.iceLostAt ??= now;
    }
    final limit = owner.wasConnected
        ? owner.iceLostAt?.add(_disconnectGrace)
        : deadline;
    if (limit == null || now.isBefore(limit)) return;
    if (!owner.incoming && owner.restartsWithoutConnection == 0) {
      await _restartIce(owner, failure: true);
      return;
    }
    if (owner.incoming && owner.restartsWithoutConnection == 0) {
      if (owner.restartRequestedAt == null) {
        try {
          _apply(owner, await _control(owner, 'ice_restart_request'));
        } on AuthFailure catch (failure) {
          if (failure.status != 422) rethrow;
          // Older authorities do not understand this action.
          owner.restartRequestedAt = now.subtract(_restartResponseGrace);
          return;
        }
        owner.restartRequestedAt = now;
        return;
      }
      if (now.difference(owner.restartRequestedAt!) < _restartResponseGrace) {
        return;
      }
    }
    final ice = owner.ice!;
    _error = switch (ice) {
      VoiceIceConfiguration(hasTurn: false, expiredTurn: true) =>
        '通话中继鉴权凭据已过期，请重新拨打或联系服务器管理员',
      VoiceIceConfiguration(hasTurn: false) => '服务端未配置可用的 TURN 中继，当前移动网络可能无法直连',
      _ when (owner.candidateTypes['relay'] ?? 0) == 0 =>
        '未能连接 TURN 中继，请检查服务器中继配置或切换网络后重试',
      _ => 'ICE 通话连接超时，请切换网络后重试',
    };
    if (ice.includesPublicTurn) _error = '$_error\n$publicTurnNotice';
    _trace(owner, 'ice_timeout');
    await end();
  }

  Future<void> _sendDescription(
    _VoiceSession owner,
    VoiceMedia media, {
    required bool offer,
  }) async {
    final action = offer ? 'offer' : 'answer';
    final sdp =
        (owner.pendingControls[action]?['sdp'] as String?) ??
        await media.describe(offer: offer);
    if (!_owns(owner)) return;
    final result = await _control(owner, action, {'sdp': sdp});
    _apply(owner, result);
    owner.localDescription =
        result.generation == owner.generation &&
        result.version == owner.status.version;
  }

  Future<void> _prepare(_VoiceSession owner) async {
    final old = owner.media;
    owner.media = null;
    await old?.close();
    if (_cleanup case final cleanup?) await cleanup;
    if (!_owns(owner)) return;
    final generation = owner.status.generation;
    owner.generation = generation;
    owner.localDescription = false;
    owner.remoteDescription = false;
    owner.confirmed = false;
    owner.signalCursor = 0;
    owner.candidates.clear();
    owner.remoteCandidates.clear();
    final ice = await _request(owner, 'ice', owner.status.lookup(owner.peer));
    if (!_owns(owner) || owner.status.generation != generation) return;
    final configuration = VoiceIceConfiguration(ice, _now());
    if (owner.restartRequestedAt != null) owner.restartsWithoutConnection++;
    owner.restartRequestedAt = null;
    owner.wasConnected = false;
    owner.iceLostAt = null;
    owner.pendingControls.clear();
    owner.candidateTypes.clear();
    owner.candidateCount = 0;
    owner.ice = configuration;
    owner.iceDeadline = _now().add(_initialIceGrace);
    final media = await openMedia(
      configuration.peer,
      (candidate) {
        if (!_owns(owner) || owner.status.generation != generation) return;
        if (++owner.candidateCount > 60) return;
        final description = candidate['candidate'] as String?;
        final kind = description == null
            ? null
            : _candidateKind.firstMatch(description)?.group(1);
        if (kind != null) {
          owner.candidateTypes.update(
            kind,
            (count) => count + 1,
            ifAbsent: () => 1,
          );
          _trace(owner, 'ice_candidate');
        }
        owner.candidates.add(candidate);
      },
      (state) {
        if (_owns(owner) && owner.status.generation == generation) {
          _trace(owner, 'ice_${state.name}');
          notifyListeners();
        }
      },
    );
    if (!_owns(owner) || owner.status.generation != generation) {
      await media.close();
      return;
    }
    owner.media = media;
    unawaited(_loadRecent(owner));
    media.mute(owner.muted || owner.listenOnly);
    if (owner.speaker && media.canSwitchSpeaker) {
      await _routeAudio(() async {
        if (_ownsMedia(owner, media) && owner.speaker) {
          await media.speaker(true);
        }
      });
    }
    // Keep signaling and lease renewal running while a system permission prompt is open.
    if (_ownsMedia(owner, media) && !owner.listenOnly) {
      unawaited(_openMicrophone(owner));
    }
  }

  Future<void> retryMicrophone() async {
    final owner = _active;
    if (owner == null) return;
    final reopening = owner.listenOnly;
    if (reopening) {
      owner.listenOnly = false;
      owner.muted = false;
      owner.media?.mute(false);
    }
    final pending = _openMicrophone(owner);
    if (reopening) notifyListeners();
    await pending;
  }

  Future<void> _openMicrophone(_VoiceSession owner) async {
    final generation = ++owner.micGeneration;
    final media = owner.media;
    if (media == null) return;
    // The media adapter shares any in-flight capture with the newer intent.
    bool success;
    try {
      success = await media.openMicrophone();
    } catch (_) {
      success = false;
    }
    if (!_ownsMedia(owner, media)) return;
    final current = owner.micGeneration == generation;
    if (current) {
      owner.micUnavailable = !success;
      owner.listenOnly = !success;
    }
    media.mute(owner.muted || owner.listenOnly);
    if (current) notifyListeners();
  }

  void listenOnly() {
    final owner = _active;
    if (owner == null) return;
    owner.micGeneration++;
    owner.micUnavailable = false;
    owner.listenOnly = true;
    owner.muted = true;
    owner.media?.mute(true);
    notifyListeners();
  }

  void toggleMute() {
    final owner = _active;
    if (owner == null) return;
    if (owner.listenOnly) {
      unawaited(retryMicrophone());
      return;
    }
    owner.muted = !owner.muted;
    owner.media?.mute(owner.muted);
    notifyListeners();
  }

  // Speaker and device selection both change the native audio route.
  Future<void> _routeAudio(Future<void> Function() action) {
    final previous = _audioRouting;
    final pending = previous == null
        ? Future<void>.sync(action)
        : previous.then((_) => action());
    final tail = pending.catchError((Object _) {});
    _audioRouting = tail;
    unawaited(
      tail.whenComplete(() {
        if (identical(_audioRouting, tail)) _audioRouting = null;
      }),
    );
    return pending;
  }

  Future<void> _applyAudioRoute(
    _VoiceSession owner,
    Future<void> Function() action,
  ) async {
    owner.routingChanges++;
    notifyListeners();
    try {
      await _routeAudio(action);
    } finally {
      owner.routingChanges--;
      if (_owns(owner)) notifyListeners();
    }
  }

  Future<void> toggleSpeaker() async {
    final owner = _active;
    final media = owner?.media;
    if (owner == null || media == null || !media.canSwitchSpeaker) return;
    await _applyAudioRoute(owner, () async {
      if (!_ownsMedia(owner, media)) return;
      final enabled = !owner.speaker;
      try {
        await media.speaker(enabled);
        if (!_ownsMedia(owner, media)) return;
        owner.speaker = enabled;
      } catch (_) {
        if (!_ownsMedia(owner, media)) return;
        _error = '无法切换扬声器';
      }
      notifyListeners();
    });
  }

  Future<List<VoiceDevice>> devices() async =>
      await _active?.media?.devices() ?? [];

  bool isSelectedDevice(VoiceDevice device) =>
      (_active?.deviceIds[device.input] ?? '') == device.id;

  Future<void> select(VoiceDevice device) async {
    final owner = _active;
    final media = owner?.media;
    if (owner == null || media == null) return;
    await _applyAudioRoute(owner, () async {
      if (!_ownsMedia(owner, media)) return;
      try {
        await media.select(device);
        if (!_ownsMedia(owner, media)) return;
        owner.deviceIds[device.input] = device.id;
        if (device.input) {
          owner.inputName = device.name;
        } else {
          owner.outputName = device.name;
        }
      } catch (_) {
        if (!_ownsMedia(owner, media)) return;
        _error = '无法切换音频设备';
      }
      notifyListeners();
    });
  }

  void _release() {
    final media = _active?.media;
    _active = null;
    _collapsed = false;
    if (media != null) {
      _cleanup = media.close().catchError((Object _) {});
    }
    if (!_disposed) notifyListeners();
  }

  static String _feedback(Object failure) {
    if (failure is WebRtcAudioUnavailable) return '音频服务不可用，请检查系统音频设备后重试';
    if (failure is AuthFailure && _uncertain(failure)) return _signalingError;
    return switch (failure is AuthFailure ? failure.code : null) {
      'call_peer_offline' => '对方暂时离线',
      'call_local_heartbeat_stale' => '本端连接暂时无法确认，请检查网络后重试',
      'call_protocol_unsupported' => '对方服务暂不支持语音通话',
      'call_device_not_selected' => '通话已在其他设备处理',
      'stale_identity' || 'unauthenticated' => '登录已失效',
      _ => '通话连接失败，请稍后重试',
    };
  }

  @override
  void dispose() {
    _disposed = true;
    _ticker?.cancel();
    session.removeIdentityListener(_identityChanged);
    _release();
    super.dispose();
  }
}

class _VoiceSession {
  _VoiceSession(
    this.identity,
    this.status,
    this.peer,
    this.incoming,
    this.conversation,
    this.name,
  );

  final AuthIdentity identity;
  final VoicePeer peer;
  final bool incoming;
  VoiceCall status;
  ConversationRef? conversation;
  String name;
  String? recentMessage;
  bool recentRequested = false;
  String? inputName;
  String? outputName;
  final deviceIds = <bool, String>{};
  int routingChanges = 0;
  VoiceMedia? media;
  int generation = -1;
  int presentedSecond = -1;
  VoiceCallState? presentedPhase;
  int signalCursor = 0;
  bool localDescription = false;
  bool remoteDescription = false;
  bool confirmed = false;
  bool muted = false;
  bool speaker = false;
  bool micUnavailable = false;
  int micGeneration = 0;
  bool listenOnly = false;
  bool accepting = false;
  bool acceptInFlight = false;
  final candidates = Queue<Map<String, dynamic>>();
  final remoteCandidates = Queue<Map<String, dynamic>>();
  VoiceNetwork network = (relay: false, weak: false);
  final timeline = Stopwatch()..start();
  final candidateTypes = <String, int>{};
  final pendingControls = <String, Map<String, dynamic>>{};
  int candidateCount = 0;
  int restartsWithoutConnection = 0;
  bool legacySignals = false;
  bool wasConnected = false;
  bool hasRenewed = false;
  DateTime? restartRequestedAt;
  DateTime? iceDeadline;
  DateTime? iceLostAt;
  DateTime? networkFailureAt;
  DateTime? retrySignalAt;
  VoiceIceConfiguration? ice;
  DateTime nextRenew = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime nextStats = DateTime.fromMillisecondsSinceEpoch(0);
}
