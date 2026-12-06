import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

const _bridge = MethodChannel('bb/macos_webrtc_smoke');
const _pollInterval = Duration(milliseconds: 100);

Future<void> runMacosWebRtcSmoke() async {
  try {
    await _exchangeMedia().timeout(const Duration(seconds: 42));
    stdout.writeln('MACOS_WEBRTC_SMOKE PASS');
    await stdout.flush();
    exit(0);
  } catch (error, stack) {
    stderr.writeln('MACOS_WEBRTC_SMOKE FAIL: $error\n$stack');
    await stderr.flush();
    exit(1);
  }
}

Future<void> _exchangeMedia() async {
  final peers = <RTCPeerConnection>[];
  try {
    for (var i = 0; i < 2; i++) {
      peers.add(
        await createPeerConnection({
          'iceServers': <Object>[],
          'sdpSemantics': 'unified-plan',
        }),
      );
    }
    final [left, right] = peers;
    await _bridge.invokeMethod<void>('startSyntheticVideo');

    await left.setLocalDescription(await left.createOffer());
    await right.setRemoteDescription(await _gatheredDescription(left));
    await right.setLocalDescription(await right.createAnswer());
    await left.setRemoteDescription(await _gatheredDescription(right));

    final deadline = Stopwatch()..start();
    var counters = <Map<String, Object?>>[];
    while (deadline.elapsed < const Duration(seconds: 18)) {
      counters = [
        for (final peer in peers) _mediaCounters(await peer.getStats()),
      ];
      if (counters.every(_hasBidirectionalUdpMedia)) {
        stdout.writeln('ICE and RTP: ${jsonEncode(counters)}');
        return;
      }
      await Future<void>.delayed(_pollInterval);
    }
    throw StateError(
      'UDP/RTP assertions did not pass: ${jsonEncode(counters)}',
    );
  } finally {
    try {
      await _bridge.invokeMethod<void>('stopSyntheticVideo');
    } finally {
      for (final peer in peers) {
        await peer.dispose();
      }
    }
  }
}

Future<RTCSessionDescription> _gatheredDescription(
  RTCPeerConnection peer,
) async {
  final deadline = Stopwatch()..start();
  while (deadline.elapsed < const Duration(seconds: 8)) {
    if (await peer.getIceGatheringState() ==
        RTCIceGatheringState.RTCIceGatheringStateComplete) {
      final description = await peer.getLocalDescription();
      if (description != null &&
          RegExp(
            r'^a=candidate:\S+\s+\d+\s+udp\s+.*\btyp host\b',
            multiLine: true,
            caseSensitive: false,
          ).hasMatch(description.sdp ?? '')) {
        return description;
      }
      throw StateError('ICE did not gather a UDP host candidate');
    }
    await Future<void>.delayed(_pollInterval);
  }
  throw StateError('ICE gathering timed out');
}

Map<String, Object?> _mediaCounters(List<StatsReport> reports) {
  final stats = {for (final report in reports) report.id: report.values};
  final transport = reports
      .where(
        (report) =>
            report.type == 'transport' &&
            report.values['selectedCandidatePairId'] != null,
      )
      .firstOrNull
      ?.values;
  final pair = stats[transport?['selectedCandidatePairId']];

  num sum(String type, String field) => reports
      .where(
        (r) =>
            r.type == type &&
            (r.values['kind'] ?? r.values['mediaType']) == 'video',
      )
      .fold<num>(
        0,
        (total, report) => total + (report.values[field] as num? ?? 0),
      );

  return {
    'icePair': pair?['state'],
    'localProtocol': stats[pair?['localCandidateId']]?['protocol'],
    'remoteProtocol': stats[pair?['remoteCandidateId']]?['protocol'],
    'dtls': transport?['dtlsState'],
    'videoPacketsSent': sum('outbound-rtp', 'packetsSent'),
    'videoPacketsReceived': sum('inbound-rtp', 'packetsReceived'),
    'videoFramesEncoded': sum('outbound-rtp', 'framesEncoded'),
  };
}

bool _hasBidirectionalUdpMedia(Map<String, Object?> stats) =>
    stats['icePair'] == 'succeeded' &&
    stats['localProtocol'] == 'udp' &&
    stats['remoteProtocol'] == 'udp' &&
    stats['dtls'] == 'connected' &&
    (stats['videoPacketsSent'] as num) >= 5 &&
    (stats['videoPacketsReceived'] as num) >= 5 &&
    (stats['videoFramesEncoded'] as num) > 0;
