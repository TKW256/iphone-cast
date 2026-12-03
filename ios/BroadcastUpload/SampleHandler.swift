import CoreMedia
import ReplayKit

final class SampleHandler: RPBroadcastSampleHandler {
    private let encoder = H264Encoder()
    private let client = StreamClient()
    private var lastOrientation: Int = -1

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        lastOrientation = -1

        encoder.onEncodedFrame = { [weak self] annexB, isKeyframe in
            self?.client.sendVideo(annexB: annexB, isKeyframe: isKeyframe)
        }

        client.onConnected = { [weak self] in
            guard let self = self else { return }
            self.encoder.requestKeyframe()
            if self.lastOrientation > 0 {
                self.client.sendOrientation(self.lastOrientation)
            }
        }

        client.onConfigReceived = { [weak self] cfg in
            self?.encoder.updateConfig(cfg)
        }

        client.onFrameDropped = { [weak self] in
            self?.encoder.requestKeyframe()
        }

        client.start()
    }

    override func broadcastPaused() {
        // Keep connection alive while paused
    }

    override func broadcastResumed() {
        encoder.requestKeyframe()
    }

    override func broadcastFinished() {
        encoder.stop()
        client.stop()
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        guard sampleBufferType == .video else { return }

        if let orientNum = CMGetAttachment(
            sampleBuffer,
            key: RPVideoSampleOrientationKey as CFString,
            attachmentModeOut: nil
        ) as? NSNumber {
            let orient = orientNum.intValue
            if orient != lastOrientation {
                lastOrientation = orient
                client.sendOrientation(orient)
            }
        }

        encoder.encode(sampleBuffer: sampleBuffer)
    }
}
