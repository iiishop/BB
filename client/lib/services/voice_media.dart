import 'dart:io';

import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;

import 'webrtc_peer.dart';

enum VoiceMediaState { connecting, connected, disconnected, failed }

typedef VoiceDevice = ({String id, String name, bool input});
typedef VoiceNetwork = ({bool relay, bool weak});

abstract interface class VoiceMedia {
  VoiceMediaState get state;
  bool get microphoneAvailable;
  bool get canSwitchSpeaker;

  Future<String> describe({required bool offer});
  Future<void> remoteDescription(String type, String sdp);
  Future<void> remoteCandidate(Map<String, dynamic> signal);
  Future<bool> openMicrophone();
  void mute(bool muted);
  Future<List<VoiceDevice>> devices();
  Future<void> select(VoiceDevice device);
  Future<void> speaker(bool enabled);
  Future<VoiceNetwork> network();
  Future<void> close();
}

typedef OpenVoiceMedia = Future<VoiceMedia> Function(
  Map<String, dynamic> ice,
  void Function(Map<String, dynamic>) candidate,
  void Function(VoiceMediaState) state,
);

class WebRtcVoiceMedia implements VoiceMedia {
  WebRtcVoiceMedia._(this._peer);

  static Future<VoiceMedia> open(
    Map<String, dynamic> configuration,
    void Function(Map<String, dynamic>) candidate,
    void Function(VoiceMediaState) state,
  ) async {
    if (Platform.isAndroid) {
      await rtc.Helper.setAndroidAudioConfiguration(
        rtc.AndroidAudioConfiguration.communication,
      );
    }
    final peer = await createWebRtcPeer(configuration);
    final media = WebRtcVoiceMedia._(peer);
    peer.onIceCandidate = (value) {
      final description = value.candidate;
      if (media._closed || description == null || description.isEmpty) return;
      candidate({
        'candidate': description,
        'sdp_mid': ?value.sdpMid,
        'sdp_mline_index': ?value.sdpMLineIndex,
      });
    };
    peer.onConnectionState = (value) {
      if (media._closed) return;
      media._state = switch (value) {
        rtc.RTCPeerConnectionState.RTCPeerConnectionStateConnected =>
          VoiceMediaState.connected,
        rtc.RTCPeerConnectionState.RTCPeerConnectionStateDisconnected =>
          VoiceMediaState.disconnected,
        rtc.RTCPeerConnectionState.RTCPeerConnectionStateFailed ||
        rtc.RTCPeerConnectionState.RTCPeerConnectionStateClosed =>
          VoiceMediaState.failed,
        _ => VoiceMediaState.connecting,
      };
      state(media._state);
    };
    try {
      // Reserving the audio sender allows a listen-only call to recover its
      // microphone with replaceTrack, without negotiating a video section.
      final audio = await peer.addTransceiver(
        kind: rtc.RTCRtpMediaType.RTCRtpMediaTypeAudio,
        init: rtc.RTCRtpTransceiverInit(
          direction: rtc.TransceiverDirection.SendRecv,
        ),
      );
      media._sender = audio.sender;
      return media;
    } catch (_) {
      await media.close();
      rethrow;
    }
  }

  final rtc.RTCPeerConnection _peer;
  rtc.RTCRtpSender? _sender;
  rtc.MediaStream? _stream;
  Future<bool>? _pendingCapture;
  VoiceMediaState _state = VoiceMediaState.connecting;
  bool _closed = false;
  bool _muted = false;

  @override
  VoiceMediaState get state => _state;

  @override
  bool get microphoneAvailable => _stream != null;

  @override
  bool get canSwitchSpeaker => Platform.isAndroid;

  @override
  Future<bool> openMicrophone() async {
    if (_closed || _sender == null) return false;
    if (_stream != null) return true;
    return _pendingCapture ??= _captureMicrophone().whenComplete(() {
      _pendingCapture = null;
    });
  }

  Future<bool> _captureMicrophone() async {
    rtc.MediaStream? capture;
    try {
      capture = await rtc.navigator.mediaDevices.getUserMedia({
        'audio': true,
        'video': false,
      });
      final tracks = capture.getAudioTracks();
      if (tracks.isEmpty || _closed) return false;
      final track = tracks.single;
      track.enabled = false;
      await _sender!.replaceTrack(track);
      if (_closed) return false;
      _stream = capture;
      capture = null;
      track.enabled = !_muted;
      return true;
    } catch (_) {
      // Platform permission and device failures leave the receive path open.
      return false;
    } finally {
      if (capture != null) await _releaseCapture(capture);
    }
  }

  @override
  void mute(bool muted) {
    _muted = muted;
    for (final track in _stream?.getAudioTracks() ?? <rtc.MediaStreamTrack>[]) {
      track.enabled = !muted;
    }
  }

  @override
  Future<String> describe({required bool offer}) async {
    // flutter_webrtc's default constraints request both audio and video.
    // Keep video in the dependency, while negotiating only audio for BB calls.
    const constraints = <String, dynamic>{
      'mandatory': {'OfferToReceiveAudio': true, 'OfferToReceiveVideo': false},
      'optional': <Object>[],
    };
    final description = offer
        ? await _peer.createOffer(constraints)
        : await _peer.createAnswer(constraints);
    final sdp = description.sdp!;
    _validateSdp(sdp);
    await _peer.setLocalDescription(description);
    return sdp;
  }

  @override
  Future<void> remoteDescription(String type, String sdp) {
    _validateSdp(sdp);
    return _peer.setRemoteDescription(rtc.RTCSessionDescription(sdp, type));
  }

  static void _validateSdp(String sdp) {
    final lines = sdp.split(RegExp(r'\r?\n'));
    final media = lines.where((line) => line.startsWith('m=')).toList();
    if (media.length != 1 ||
        !RegExp(r'^m=audio \d+ (UDP|TCP)/TLS/RTP/SAVPF ')
            .hasMatch(media.single) ||
        !lines.any((line) => line.startsWith('a=fingerprint:'))) {
      throw const FormatException('Expected DTLS-SRTP audio');
    }
  }

  @override
  Future<void> remoteCandidate(Map<String, dynamic> signal) =>
      _peer.addCandidate(
        rtc.RTCIceCandidate(
          signal['candidate'] as String,
          signal['sdp_mid'] as String?,
          signal['sdp_mline_index'] as int?,
        ),
      );

  @override
  Future<List<VoiceDevice>> devices() async => [
    for (final device in await rtc.navigator.mediaDevices.enumerateDevices())
      if (device.kind == 'audioinput' || device.kind == 'audiooutput')
        (
          id: device.deviceId,
          name: device.label,
          input: device.kind == 'audioinput',
        ),
  ];

  @override
  Future<void> select(VoiceDevice device) => device.input
      ? rtc.Helper.selectAudioInput(device.id)
      : rtc.Helper.selectAudioOutput(device.id);

  @override
  Future<void> speaker(bool enabled) => rtc.Helper.setSpeakerphoneOn(enabled);

  @override
  Future<VoiceNetwork> network() async {
    final stats = await _peer.getStats();
    final selected = stats
        .where((item) => item.type == 'transport')
        .map((item) => item.values['selectedCandidatePairId'])
        .firstOrNull;
    final pair = stats
        .where(
          (item) =>
              item.type == 'candidate-pair' &&
              (item.id == selected ||
                  (selected == null &&
                      item.values['nominated'] == true &&
                      item.values['state'] == 'succeeded')),
        )
        .firstOrNull;
    if (pair == null) return (relay: false, weak: false);
    final local = pair.values['localCandidateId'];
    final remote = pair.values['remoteCandidateId'];
    final rtt = pair.values['currentRoundTripTime'];
    return (
      relay: stats.any(
        (item) =>
            (item.id == local || item.id == remote) &&
            item.values['candidateType'] == 'relay',
      ),
      weak: rtt is num && rtt >= 0.4,
    );
  }

  static Future<void> _releaseCapture(rtc.MediaStream stream) async {
    final tracks = stream.getTracks();
    for (final track in tracks) {
      track.enabled = false;
    }
    try {
      await Future.wait(tracks.map((track) => track.stop()));
    } finally {
      await stream.dispose();
    }
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    final capture = _stream;
    _stream = null;
    try {
      if (capture != null) await _releaseCapture(capture);
    } finally {
      try {
        await _peer.close();
      } finally {
        try {
          // Android can acquire audio focus when a permission prompt finishes.
          // Dispose the last peer after any late capture has stopped its tracks.
          if (_pendingCapture case final capture?) await capture;
        } finally {
          await _peer.dispose();
        }
      }
    }
  }
}
