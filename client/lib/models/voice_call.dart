import 'conversation_models.dart';

/// Private voice wire types from the shared bb-audio-v1 contract.
typedef VoicePeer = ({String instanceId, String userId});

final _instanceId = RegExp(r'^[a-f0-9]{64}$');
final voiceCallId = RegExp(r'^[a-f0-9]{32}$');

VoicePeer voicePeerFromJson(Object? value) {
  if (value
      case {'instance_id': final String instance, 'user_id': final String user}
      when _instanceId.hasMatch(instance) && voiceCallId.hasMatch(user)) {
    return (instanceId: instance, userId: user);
  }
  throw const FormatException('Invalid voice participant');
}

Map<String, String> voicePeerJson(VoicePeer peer) => {
  'instance_id': peer.instanceId,
  'user_id': peer.userId,
};

enum VoiceCallState { ringing, connecting, active, ended }

enum VoiceCallEnd { completed, missed, rejected, cancelled }

class VoiceCall {
  VoiceCall.fromJson(Map<String, dynamic> json)
    : id = json['call_id'] as String,
      caller = voicePeerFromJson(json['caller']),
      callee = voicePeerFromJson(json['callee']),
      peerUserId = json['peer_user_id'] as String,
      peerDomain =
          (json['peer_origin'] as Map<String, dynamic>)['domain'] as String?,
      peerInstance =
          (json['peer_origin'] as Map<String, dynamic>)['instance_id']
              as String,
      state = VoiceCallState.values.byName(json['state'] as String),
      version = json['state_version'] as int,
      generation = json['ice_generation'] as int,
      expiresAt = json['expires_at'] as num,
      acceptedHere = json['accepted_here'] as bool,
      selected = json['selected'] as bool,
      connectedAt = json['connected_at'] as num?,
      endedAt = json['ended_at'] as num?,
      endReason = json['end_reason'] == null
          ? null
          : VoiceCallEnd.values.byName(json['end_reason'] as String) {
    if (!voiceCallId.hasMatch(id) ||
        version < 1 ||
        generation < 0 ||
        !expiresAt.isFinite ||
        expiresAt <= 0) {
      throw const FormatException('Invalid voice call');
    }
  }

  final String id;
  final VoicePeer caller;
  final VoicePeer callee;
  final String peerUserId;
  final String peerInstance;
  final String? peerDomain;
  final VoiceCallState state;
  final int version;
  final int generation;
  final num expiresAt;
  final bool acceptedHere;
  final bool selected;
  final num? connectedAt;
  final num? endedAt;
  final VoiceCallEnd? endReason;

  bool get crossServer => caller.instanceId != callee.instanceId;
  bool get ended => state == VoiceCallState.ended;

  bool validAt(DateTime now) => expiresAt * 1000 > now.millisecondsSinceEpoch;

  Map<String, dynamic> toJson() => {
    'call_id': id,
    'caller': voicePeerJson(caller),
    'callee': voicePeerJson(callee),
    'peer_user_id': peerUserId,
    'peer_origin': {'instance_id': peerInstance, 'domain': peerDomain},
    'state': state.name,
    'state_version': version,
    'ice_generation': generation,
    'expires_at': expiresAt,
    'accepted_here': acceptedHere,
    'selected': selected,
    'connected_at': connectedAt,
    'ended_at': endedAt,
    'end_reason': endReason?.name,
  };

  Map<String, dynamic> lookup(VoicePeer peer) => {
    'peer': voicePeerJson(peer),
    'call_id': id,
  };

  Map<String, dynamic> fence(VoicePeer peer) => {
    ...lookup(peer),
    'state_version': version,
    'ice_generation': generation,
    'expires_at': expiresAt,
  };
}

typedef VoiceEventSelector = ({
  String? peerAccount,
  ConversationRef? conversation,
});

class VoiceEventAddress {
  VoiceEventAddress.fromJson(Map<String, dynamic> json)
    : conversation = ConversationRef.fromJson(json['conversation']),
      peerAccount = json['peer_account'] as String? {
    if (!conversation.isDirect ||
        (opaqueDirectConversationIdPattern.hasMatch(conversation.id)
            ? peerAccount != null
            : peerAccount == null ||
                  !conversation.containsDirectAccount(peerAccount!))) {
      throw const FormatException('Invalid voice conversation');
    }
  }

  final ConversationRef conversation;
  final String? peerAccount;

  bool matches(VoiceEventSelector? selector) =>
      selector == null ||
      (selector.peerAccount == null || peerAccount == selector.peerAccount) &&
          (selector.conversation == null ||
              conversation == selector.conversation);

  Map<String, dynamic> toJson() => {
    'conversation': conversation.toJson(),
    'peer_account': peerAccount,
  };
}

class VoiceCallRecord {
  VoiceCallRecord.fromJson(Map<String, dynamic> json)
    : id = json['call_id'] as String,
      caller = voicePeerFromJson(json['caller']),
      callee = voicePeerFromJson(json['callee']),
      outgoing = json['direction'] == 'outgoing',
      reason = VoiceCallEnd.values.byName(json['reason'] as String),
      duration = json['duration_seconds'] as int?;

  final String id;
  final VoicePeer caller;
  final VoicePeer callee;
  final bool outgoing;
  final VoiceCallEnd reason;
  final int? duration;

  VoicePeer get peer => outgoing ? callee : caller;

  Map<String, dynamic> toJson() => {
    'call_id': id,
    'caller': voicePeerJson(caller),
    'callee': voicePeerJson(callee),
    'direction': outgoing ? 'outgoing' : 'incoming',
    'reason': reason.name,
    'duration_seconds': duration,
  };
}
