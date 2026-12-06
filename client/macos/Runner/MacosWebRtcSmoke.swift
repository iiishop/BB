import CoreVideo
import Dispatch
import FlutterMacOS
import Foundation
import WebRTC
import flutter_webrtc

final class MacosWebRtcSmoke {
  private var timer: DispatchSourceTimer?

  func register(with messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "bb/macos_webrtc_smoke", binaryMessenger: messenger)
    channel.setMethodCallHandler { [self] call, reply in
      switch call.method {
      case "startSyntheticVideo":
        reply(start())
      case "stopSyntheticVideo":
        timer?.cancel()
        timer = nil
        reply(nil)
      default:
        reply(FlutterMethodNotImplemented)
      }
    }
  }

  private func start() -> FlutterError? {
    guard timer == nil, let plugin = FlutterWebRTCPlugin.sharedSingleton(),
      let factory = plugin.peerConnectionFactory,
      let peers = plugin.peerConnections?.allValues as? [RTCPeerConnection],
      peers.count == 2
    else {
      return failure("Two fresh Flutter WebRTC peers are required.")
    }

    // Software frames exercise RTP without requesting camera or screen access.
    var pixelBuffer: CVPixelBuffer?
    guard CVPixelBufferCreate(kCFAllocatorDefault, 320, 240, kCVPixelFormatType_32BGRA,
                              nil, &pixelBuffer) == kCVReturnSuccess,
      let buffer = pixelBuffer
    else {
      return failure("Could not allocate the synthetic video buffer.")
    }
    CVPixelBufferLockBaseAddress(buffer, [])
    if let pixels = CVPixelBufferGetBaseAddress(buffer) {
      memset(pixels, 0x70, CVPixelBufferGetDataSize(buffer))
    }
    CVPixelBufferUnlockBaseAddress(buffer, [])

    var sources: [(RTCVideoSource, RTCVideoCapturer)] = []
    for peer in peers {
      let id = UUID().uuidString
      let source = factory.videoSource()
      let track = factory.videoTrack(with: source, trackId: id)
      guard peer.add(track, streamIds: [id]) != nil else {
        return failure("Could not attach synthetic video to the peer.")
      }
      sources.append((source, RTCVideoCapturer(delegate: source)))
    }

    let frameBuffer = RTCCVPixelBuffer(pixelBuffer: buffer)
    let frameTimer = DispatchSource.makeTimerSource(queue: .main)
    frameTimer.schedule(deadline: .now(), repeating: .milliseconds(100))
    frameTimer.setEventHandler {
      let frame = RTCVideoFrame(buffer: frameBuffer, rotation: ._0,
                               timeStampNs: Int64(DispatchTime.now().uptimeNanoseconds))
      for (source, capturer) in sources { source.capturer(capturer, didCapture: frame) }
    }
    timer = frameTimer
    frameTimer.resume()
    return nil
  }

  private func failure(_ message: String) -> FlutterError {
    FlutterError(code: "webrtc_smoke", message: message, details: nil)
  }
}
