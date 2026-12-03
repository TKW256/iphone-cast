import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

struct EncoderConfig: Equatable {
    var maxDim: Int = 1280
    var fps: Int = 60
    var bitrate: Int = 6_000_000
}

final class H264Encoder {
    private let queue = DispatchQueue(label: "iphonecast.encoder.queue", qos: .userInteractive)
    private var session: VTCompressionSession?
    private var config = EncoderConfig()
    private var encodedWidth: Int = 0
    private var encodedHeight: Int = 0
    private var forceKeyframe: Bool = true
    private var lastEncodeTime: CFTimeInterval = 0
    private var isStopped: Bool = false

    var onEncodedFrame: ((Data, Bool) -> Void)?

    func updateConfig(_ newConfig: EncoderConfig) {
        queue.async { [weak self] in
            guard let self = self, !self.isStopped else { return }
            if self.config != newConfig {
                self.config = newConfig
                self.invalidateSession()
                self.forceKeyframe = true
            }
        }
    }

    func requestKeyframe() {
        queue.async { [weak self] in
            self?.forceKeyframe = true
        }
    }

    func encode(sampleBuffer: CMSampleBuffer) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let duration = CMSampleBufferGetDuration(sampleBuffer)

        queue.async { [weak self] in
            guard let self = self, !self.isStopped else { return }
            autoreleasepool {
                self.encodeOnQueue(pixelBuffer: pixelBuffer, pts: pts, duration: duration)
            }
        }
    }

    func stop() {
        queue.sync {
            isStopped = true
            invalidateSession()
        }
    }

    private func encodeOnQueue(pixelBuffer: CVPixelBuffer, pts: CMTime, duration: CMTime) {
        // At 120fps+, disable software throttling so every ReplayKit frame is encoded immediately
        if config.fps < 120 {
            let now = CFAbsoluteTimeGetCurrent()
            let minInterval = 1.0 / Double(max(10, config.fps)) * 0.85
            if !forceKeyframe && (now - lastEncodeTime) < minInterval {
                return
            }
            lastEncodeTime = now
        }

        let srcW = CVPixelBufferGetWidth(pixelBuffer)
        let srcH = CVPixelBufferGetHeight(pixelBuffer)
        guard srcW > 0, srcH > 0 else { return }

        let (dstW, dstH) = computeOutputSize(srcW: srcW, srcH: srcH, maxDim: config.maxDim)
        if session == nil || dstW != encodedWidth || dstH != encodedHeight {
            setupSession(width: dstW, height: dstH)
        }
        guard let session = session else { return }

        var frameProps: CFDictionary?
        if forceKeyframe {
            frameProps = [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
            forceKeyframe = false
        }

        VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: duration,
            frameProperties: frameProps,
            sourceFrameRefcon: nil,
            infoFlagsOut: nil
        )
    }

    private func computeOutputSize(srcW: Int, srcH: Int, maxDim: Int) -> (Int, Int) {
        let clampedMax = max(320, min(maxDim, 2560))
        let longest = max(srcW, srcH)
        let scale = longest > clampedMax ? Double(clampedMax) / Double(longest) : 1.0
        let w = max(16, (Int(Double(srcW) * scale) / 2) * 2)
        let h = max(16, (Int(Double(srcH) * scale) / 2) * 2)
        return (w, h)
    }

    private func setupSession(width: Int, height: Int) {
        invalidateSession()

        var newSession: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: H264Encoder.compressionCallback,
            refcon: Unmanaged.passUnretained(self).toOpaque(),
            compressionSessionOut: &newSession
        )
        guard status == noErr, let s = newSession else { return }

        let fps = max(15, min(config.fps, 120))
        let bitrate = max(1_000_000, min(config.bitrate, 25_000_000))
        let dataRateLimit = max(bitrate / 4, 300_000)
        let profile = fps > 60
            ? kVTProfileLevel_H264_Main_AutoLevel
            : kVTProfileLevel_H264_Baseline_AutoLevel

        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel, value: profile)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: fps))
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: fps))
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: 1.0))
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bitrate))
        VTSessionSetProperty(
            s,
            key: kVTCompressionPropertyKey_DataRateLimits,
            value: [NSNumber(value: dataRateLimit), NSNumber(value: 1)] as CFArray
        )

        VTCompressionSessionPrepareToEncodeFrames(s)
        self.session = s
        self.encodedWidth = width
        self.encodedHeight = height
        self.forceKeyframe = true
    }

    private func invalidateSession() {
        if let s = session {
            VTCompressionSessionCompleteFrames(s, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(s)
            session = nil
        }
        encodedWidth = 0
        encodedHeight = 0
    }

    private static let compressionCallback: VTCompressionOutputCallback = {
        outputCallbackRefCon, _, status, _, sampleBuffer in
        guard status == noErr,
              let refCon = outputCallbackRefCon,
              let sampleBuffer = sampleBuffer else {
            return
        }
        let encoder = Unmanaged<H264Encoder>.fromOpaque(refCon).takeUnretainedValue()
        encoder.handleEncodedSample(sampleBuffer)
    }

    private func handleEncodedSample(_ sampleBuffer: CMSampleBuffer) {
        guard CMSampleBufferDataIsReady(sampleBuffer) else { return }

        var isKeyframe = true
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
           let first = attachments.first,
           let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool {
            isKeyframe = !notSync
        }

        let startCode: [UInt8] = [0x00, 0x00, 0x00, 0x01]
        var annexB = Data()
        annexB.reserveCapacity(65536)

        // Prepend SPS + PPS on every IDR keyframe so PC decoder locks on instantly
        if isKeyframe, let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer) {
            for idx in 0..<2 {
                var paramPtr: UnsafePointer<UInt8>?
                var paramSize: Int = 0
                let st = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    formatDesc,
                    parameterSetIndex: idx,
                    parameterSetPointerOut: &paramPtr,
                    parameterSetSizeOut: &paramSize,
                    parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: nil
                )
                if st == noErr, let ptr = paramPtr, paramSize > 0 {
                    annexB.append(contentsOf: startCode)
                    annexB.append(ptr, count: paramSize)
                }
            }
        }

        // Convert AVCC length-prefixed NALUs into Annex-B start-code NALUs (ARM64 alignment-safe)
        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        var totalLength: Int = 0
        var dataPtr: UnsafeMutablePointer<Int8>?
        let status = CMBlockBufferGetDataPointer(
            blockBuffer,
            atOffset: 0,
            lengthAtOffsetOut: nil,
            totalLengthOut: &totalLength,
            dataPointerOut: &dataPtr
        )
        guard status == kCMBlockBufferNoErr, let rawPtr = dataPtr, totalLength > 4 else { return }

        let bytes = UnsafeRawPointer(rawPtr).assumingMemoryBound(to: UInt8.self)
        var offset = 0
        while offset + 4 <= totalLength {
            let naluLen = Int(
                (UInt32(bytes[offset]) << 24) |
                (UInt32(bytes[offset + 1]) << 16) |
                (UInt32(bytes[offset + 2]) << 8) |
                UInt32(bytes[offset + 3])
            )
            offset += 4
            if naluLen <= 0 || offset + naluLen > totalLength {
                break
            }
            annexB.append(contentsOf: startCode)
            annexB.append(bytes.advanced(by: offset), count: naluLen)
            offset += naluLen
        }

        if !annexB.isEmpty {
            onEncodedFrame?(annexB, isKeyframe)
        }
    }
}
