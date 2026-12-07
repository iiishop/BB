import 'dart:io';

import 'package:bb_client/services/voice_media.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:integration_test/integration_test.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'native audio negotiates one MID and sends audio in both roles',
    (tester) async {
      for (final callerIndex in [0, 1]) {
        final endpoints = <WebRtcVoiceMedia>[];
        final candidates = [<Map<String, dynamic>>[], <Map<String, dynamic>>[]];
        try {
          for (var index = 0; index < 2; index++) {
            endpoints.add(
              await WebRtcVoiceMedia.open(
                {'sdpSemantics': 'unified-plan', 'iceServers': <Object>[]},
                candidates[index].add,
                (_) {},
              ) as WebRtcVoiceMedia,
            );
          }
          final caller = endpoints[callerIndex];
          final callee = endpoints[1 - callerIndex];
          final callerCapture = caller.openMicrophone();
          final calleeCapture = callee.openMicrophone();

          final offer = await caller.describe(offer: true);
          expect(await callee.peerForTesting.getTransceivers(), isEmpty);
          await callee.remoteDescription('offer', offer);
          final answer = await callee.describe(offer: false);
          await caller.remoteDescription('answer', answer);
          expect(await Future.wait([callerCapture, calleeCapture]), [
            true,
            true,
          ]);

          final mid = RegExp(
            r'^a=mid:([^\s]+)',
            multiLine: true,
          ).firstMatch(offer)!.group(1);
          for (final sdp in [offer, answer]) {
            expect(
              RegExp(r'^m=', multiLine: true).allMatches(sdp),
              hasLength(1),
            );
            expect(sdp, contains('a=mid:$mid'));
            expect(sdp, contains('a=sendrecv'));
          }
          for (final endpoint in endpoints) {
            final audio =
                (await endpoint.peerForTesting.getTransceivers()).single;
            expect(audio.mid, mid);
            expect(
              await audio.getCurrentDirection(),
              rtc.TransceiverDirection.SendRecv,
            );
            expect(audio.sender.track?.kind, 'audio');
            expect(audio.receiver.track?.kind, 'audio');
          }

          final positions = [0, 0];
          final limit = Stopwatch()..start();
          final received = [false, false];
          while (limit.elapsed < const Duration(seconds: 12)) {
            for (var index = 0; index < 2; index++) {
              final peer = endpoints[index];
              final incoming = candidates[1 - index];
              while (positions[index] < incoming.length) {
                await peer.remoteCandidate(incoming[positions[index]++]);
              }
              final stats = await peer.peerForTesting.getStats();
              received[index] = stats.any(
                (report) =>
                    report.type == 'inbound-rtp' &&
                    report.values['kind'] == 'audio' &&
                    (report.values['packetsReceived'] as num? ?? 0) > 0 &&
                    (report.values['totalAudioEnergy'] as num? ?? 0) > 0,
              );
            }
            if (received.every((value) => value)) break;
            await Future<void>.delayed(const Duration(milliseconds: 100));
          }
          expect(received, [
            true,
            true,
          ], reason: 'caller endpoint $callerIndex');
        } finally {
          for (final endpoint in endpoints) {
            await endpoint.close();
          }
        }
      }
    },
    // The probe requires an isolated Pulse server with a synthetic tone as
    // its default source so routine CI never opens the user's microphone.
    skip:
        !Platform.isLinux ||
        Platform.environment['BB_VOICE_AUDIO_PROBE'] != '1',
  );
}
