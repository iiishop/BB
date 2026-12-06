import 'dart:io';

import 'package:flutter_webrtc/flutter_webrtc.dart' as webrtc;

/// The Linux native audio factory can abort if its audio backend is unavailable.
class WebRtcAudioUnavailable implements Exception {
  const WebRtcAudioUnavailable();
}

/// Call before creating a Linux audio session. Probe again after a user retry.
Future<bool> isWebRtcAudioBackendAvailable() async {
  if (!Platform.isLinux) return true;
  try {
    final pulse = await Process.run('timeout', ['5s', 'pactl', 'info']);
    return pulse.exitCode == 0;
  } on ProcessException {
    return false;
  }
}

/// Both PulseAudio and PipeWire-Pulse expose the Pulse server checked above.
Future<webrtc.RTCPeerConnection> createWebRtcPeer(
  Map<String, dynamic> configuration,
) async {
  if (!await isWebRtcAudioBackendAvailable()) {
    throw const WebRtcAudioUnavailable();
  }
  return webrtc.createPeerConnection(configuration);
}
