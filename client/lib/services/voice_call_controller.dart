import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';

import '../models/auth_models.dart';
import '../models/chat_models.dart' show TextPart;
import '../models/conversation_models.dart';
import '../models/voice_call.dart';
import 'auth_session.dart';
import 'chat_api_client.dart';
import 'client_identity.dart';
import 'voice_media.dart';
import 'webrtc_peer.dart';

/// One local call and media owner for the signed-in application. Routes and
/// windows only present this state. The headless Dart process never creates it.
class VoiceCallController extends ChangeNotifier {
  VoiceCallController({
    required this.session,
    required this.api,
    required this.peerName,
    this.openMedia = WebRtcVoiceMedia.open,
    DateTime Function()? clock,
  }) : _now = clock ?? DateTime.now {
    session.addIdentityListener(_identityChanged);
  }

  final AuthSession session;
  final ChatApiClient api;
  final Future<String> Function(String token, String userId) peerName;
  final OpenVoiceMedia openMedia;
  final DateTime Function() _now;
  final _dismissed = <String, num>{};
  Timer? _ticker;
  _VoiceSession? _active;
  AuthIdentity? _workerIdentity;
  Future<void>? _cleanup;
  Future<void> _audioRouting = Future.value();
  int _eventsCursor = 0;
  DateTime _nextEvents = DateTime.fromMillisecondsSinceEpoch(0);
  bool _polling = false;
  bool _disposed = false;
  bool _visible = true;
  bool _inviting = false;
  bool _collapsed = false;
  int _inlineStrips = 0;
  String? _error;

  VoiceCall? get call => _active?.status;
  ConversationRef? get conversation => _active?.conversation;
  String get name => _active?.name ?? '语音通话';
  bool get incoming => _active?.incoming ?? false;
  bool get inviting => _inviting;
  bool get answering => _active?.busy ?? false;
  String? get recentMessage => _active?.recentMessage;
  String get deviceSummary {
    final owner = _active;
    return '输入 ${owner?.inputName ?? '系统默认'} · 输出 ${owner?.outputName ?? '系统默认'}';
  }

  bool get collapsed => _collapsed;
  bool get hasInlineStrip => _inlineStrips > 0;

  void inlineStripMounted(bool mounted) {
    if (_disposed) return;
    _inlineStrips += mounted ? 1 : -1;
    notifyListeners();
  }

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
      if (current.status.state == VoiceCallState.ringing && current.incoming) {
        // Ringing is foreground-only. An unhandled invitation can still reach
        // another device or be shown on return while its lease remains valid.
        _release();
        _eventsCursor = 0;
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
      final operationId = newOwnerKey();
      final payload = {
        ...target,
        'protocol': 'bb-audio-v1',
        'operation_id': operationId,
      };
      Map<String, dynamic> result;
      try {
        result = await api.voiceRequest(identity.token, action, payload);
      } on AuthFailure catch (failure) {
        if (!_uncertain(failure) || !session.isCurrent(identity)) rethrow;
        // Retrying the exact payload preserves the operation id even when
        // invite-user did not yet return the canonical federation reference.
        result = await api.voiceRequest(identity.token, action, payload);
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

  Future<void> tick() async {
    final identity = session.identity;
    if (_disposed || identity == null) return;
    // A slow HTTP response must not extend the local media lease.
    final current = _active;
    if (current != null && !current.status.validAt(_now())) {
      _dismissed[current.status.id] = current.status.expiresAt;
      _release();
    }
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
      if (_visible && !_now().isBefore(_nextEvents)) {
        await _replay(identity);
        if (_disposed || !session.isCurrent(identity)) return;
        _nextEvents = _now().add(const Duration(seconds: 1));
      }
      final owner = _active;
      requestOwner = owner;
      if (owner != null && _owns(owner)) {
        if (owner.status.state == VoiceCallState.ringing) {
          if (!owner.busy) _apply(owner, await _read(owner));
        } else if (!owner.busy) {
          await _exchange(owner);
        }
        if (_owns(owner)) {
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
        _error = _feedback(failure);
        _dismissed[owner.status.id] = owner.status.expiresAt;
        _release();
      } else if (_active == null) {
        _nextEvents = _now().add(const Duration(seconds: 3));
      }
    } finally {
      _polling = false;
    }
  }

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
        final found = event.call;
        if (found == null) continue;
        final current = _active;
        if (current?.status.id == found.id) {
          current!.conversation = event.conversation;
          _apply(current, found);
          continue;
        }
        if (event.type != 'call.incoming' ||
            found.state != VoiceCallState.ringing ||
            !found.validAt(_now()) ||
            _dismissed.containsKey(found.id)) {
          continue;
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
          continue;
        }
        _active = ring;
        _error = null;
        notifyListeners();
        unawaited(_loadName(ring));
      }
    } while (more);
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
  ) => api.voiceRequest(owner.identity.token, action, payload);

  Future<VoiceCall> _read(_VoiceSession owner) async => VoiceCall.fromJson(
    await _request(owner, 'status', owner.status.lookup(owner.peer)),
  );

  void _apply(_VoiceSession owner, VoiceCall next) {
    if (!_owns(owner) ||
        next.id != owner.status.id ||
        next.version < owner.status.version ||
        (next.version == owner.status.version &&
            next.expiresAt < owner.status.expiresAt)) {
      return;
    }
    owner.status = next;
    if (next.ended ||
        !next.validAt(_now()) ||
        (!next.selected && next.state != VoiceCallState.ringing)) {
      _dismissed[next.id] = next.expiresAt;
      _release();
    }
  }

  static bool _uncertain(AuthFailure failure) =>
      failure.status >= 500 || failure.code == 'network_error';

  Future<VoiceCall> _control(
    _VoiceSession owner,
    String action, [
    Map<String, dynamic> data = const {},
  ]) async {
    final operationId = newOwnerKey();
    final payload = {
      ...owner.status.fence(owner.peer),
      'action': action,
      'operation_id': operationId,
      ...data,
    };
    try {
      return _result(await _request(owner, 'control', payload));
    } on AuthFailure catch (failure) {
      if (failure.code == 'call_stale') return _read(owner);
      if (!_uncertain(failure) || !session.isCurrent(owner.identity)) rethrow;
      // Stop local media at the first failed network round trip. A later
      // lookup reconciles the server action without resuming the audio.
      if (action != 'accept' &&
          action != 'reject' &&
          action != 'cancel' &&
          action != 'hangup' &&
          action != 'busy') {
        rethrow;
      }
      return _result(
        await _request(owner, 'operation', {
          'peer': voicePeerJson(owner.peer),
          'operation_id': operationId,
        }),
      );
    }
  }

  Future<void> accept() async {
    final owner = _active;
    if (owner == null ||
        !owner.incoming ||
        owner.busy ||
        owner.status.state != VoiceCallState.ringing) {
      return;
    }
    owner.busy = true;
    notifyListeners();
    try {
      final value = await _control(owner, 'accept');
      _apply(owner, value);
      if (!_owns(owner) && value.selected && !value.ended) {
        owner.status = value;
        await _finishRemote(owner, 'hangup');
      }
    } catch (failure) {
      if (_owns(owner)) {
        _error = _feedback(failure);
        _release();
      }
    } finally {
      owner.busy = false;
      if (_owns(owner)) notifyListeners();
    }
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

    final page = await _request(owner, 'signals', {
      ...owner.status.fence(owner.peer),
      'after_cursor': owner.signalCursor,
    });
    _apply(owner, _result(page));
    if (!_owns(owner) || owner.generation != owner.status.generation) return;
    for (final item in page['items'] as List<dynamic>) {
      final signal = item as Map<String, dynamic>;
      if (!_owns(owner)) return;
      if (signal['ice_generation'] != owner.generation) throw upstreamMalformed;
      final kind = signal['kind'] as String;
      if (kind == 'candidate') {
        if (owner.remoteDescription) {
          await media.remoteCandidate(signal);
        } else {
          owner.remoteCandidates.add(signal);
        }
      } else {
        await media.remoteDescription(kind, signal['sdp'] as String);
        owner.remoteDescription = true;
        for (final waiting in owner.remoteCandidates) {
          if (!_owns(owner)) return;
          await media.remoteCandidate(waiting);
        }
        owner.remoteCandidates.clear();
        if (kind == 'offer') await _sendDescription(owner, media, offer: false);
      }
    }
    owner.signalCursor = page['next_cursor'] as int;
    if (!_owns(owner) || owner.generation != owner.status.generation) return;
    // Offer or answer must be committed before the gathered candidates.
    while (owner.localDescription &&
        owner.candidates.isNotEmpty &&
        _owns(owner)) {
      _apply(
        owner,
        await _control(owner, 'candidate', owner.candidates.removeFirst()),
      );
      if (owner.generation != owner.status.generation) return;
    }
    if (!_owns(owner)) return;
    final now = _now();
    final connected =
        media.state == VoiceMediaState.connected &&
        owner.localDescription &&
        owner.remoteDescription;
    if (!now.isBefore(owner.nextRenew) || (connected && !owner.confirmed)) {
      _apply(
        owner,
        await _control(owner, 'renew', {
          if (connected) 'media_connected': true,
        }),
      );
      owner.confirmed |= connected;
      owner.nextRenew = now.add(const Duration(seconds: 10));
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
    final restartAt = owner.refreshAt;
    final failed = media.state == VoiceMediaState.failed;
    if (!owner.incoming &&
        ((restartAt != null && !now.isBefore(restartAt)) ||
            (failed && !now.isBefore(owner.nextRestart)))) {
      _apply(owner, await _control(owner, 'ice_restart'));
      owner.nextRestart = now.add(const Duration(seconds: 15));
    }
  }

  Future<void> _sendDescription(
    _VoiceSession owner,
    VoiceMedia media, {
    required bool offer,
  }) async {
    final sdp = await media.describe(offer: offer);
    if (!_owns(owner)) return;
    final result = await _control(owner, offer ? 'offer' : 'answer', {
      'sdp': sdp,
    });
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
    final turn = ice['turn'] as Map<String, dynamic>?;
    owner.refreshAt = turn == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch(
            ((turn['refresh_at'] as num) * 1000).toInt(),
          ).add(const Duration(seconds: 15));
    final stun = (ice['stun_urls'] as List<dynamic>).cast<String>();
    final media = await openMedia(
      {
        'sdpSemantics': 'unified-plan',
        'iceTransportPolicy': 'all',
        'iceServers': [
          if (stun.isNotEmpty) {'urls': stun},
          if (turn != null)
            {
              'urls': turn['urls'],
              'username': turn['username'],
              'credential': turn['credential'],
            },
        ],
      },
      (candidate) {
        if (_owns(owner) && owner.status.generation == generation) {
          owner.candidates.add(candidate);
        }
      },
      (_) {
        if (_owns(owner)) notifyListeners();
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
    final pending = _audioRouting.then((_) => action());
    _audioRouting = pending.catchError((Object _) {});
    return pending;
  }

  Future<void> toggleSpeaker() async {
    final owner = _active;
    final media = owner?.media;
    if (owner == null || media == null || !media.canSwitchSpeaker) return;
    await _routeAudio(() async {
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

  Future<void> select(VoiceDevice device) async {
    final owner = _active;
    final media = owner?.media;
    if (owner == null || media == null) return;
    await _routeAudio(() async {
      if (!_ownsMedia(owner, media)) return;
      try {
        await media.select(device);
        if (!_ownsMedia(owner, media)) return;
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
    return switch (failure is AuthFailure ? failure.code : null) {
      'call_peer_offline' => '对方暂时离线',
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
  bool busy = false;
  final candidates = Queue<Map<String, dynamic>>();
  final remoteCandidates = <Map<String, dynamic>>[];
  VoiceNetwork network = (relay: false, weak: false);
  DateTime? refreshAt;
  DateTime nextRenew = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime nextStats = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime nextRestart = DateTime.fromMillisecondsSinceEpoch(0);
}
