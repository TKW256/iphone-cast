import AVFoundation
import CoreImage
import Photos
import SwiftUI
import UIKit

enum PhotoDestination: String, CaseIterable {
    case pcOnly = "PCへ送信"
    case phoneOnly = "iPhone保存"
    case both = "両方"
}

final class SilentCameraController: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    @Published var permissionGranted: Bool = false
    @Published var isUsingFrontCamera: Bool = false
    @Published var isTorchOn: Bool = false
    @Published var lastCapturedImage: UIImage?

    // Pro camera controls
    @Published var displayZoom: CGFloat = 1.0
    @Published var minDisplayZoom: CGFloat = 1.0
    @Published var maxDisplayZoom: CGFloat = 10.0
    @Published var zoomPresets: [CGFloat] = [1.0, 2.0, 3.0]
    @Published var exposureBias: Float = 0.0
    @Published var minExposureBias: Float = -2.0
    @Published var maxExposureBias: Float = 2.0
    @Published var isAFAE_Locked: Bool = false
    @Published var activeResolutionLabel: String = "4K"

    let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "iphonecast.camera.session")
    private let outputQueue = DispatchQueue(label: "iphonecast.camera.output", qos: .userInteractive)
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private var videoOutput = AVCaptureVideoDataOutput()
    private var currentDevice: AVCaptureDevice?
    private var wideBaseZoom: CGFloat = 1.0
    private var isConfigured = false

    private let captureLock = NSLock()
    private var pendingCaptureCompletion: ((UIImage?, Data?) -> Void)?

    func start() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            DispatchQueue.main.async { self.permissionGranted = true }
            configureAndStart()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async { self?.permissionGranted = granted }
                if granted {
                    self?.configureAndStart()
                }
            }
        default:
            DispatchQueue.main.async { self.permissionGranted = false }
        }
    }

    func stop() {
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            self.setTorchLocked(false)
            if self.session.isRunning {
                self.session.stopRunning()
            }
        }
    }

    func toggleCamera() {
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            self.setTorchLocked(false)
            let nextFront = !self.isUsingFrontCamera
            self.reconfigureInput(useFront: nextFront)
            DispatchQueue.main.async {
                self.isUsingFrontCamera = nextFront
                self.isTorchOn = false
                self.isAFAE_Locked = false
                self.exposureBias = 0.0
            }
        }
    }

    func toggleTorch() {
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            let next = !self.isTorchOn
            let actual = self.setTorchLocked(next)
            DispatchQueue.main.async {
                self.isTorchOn = actual
            }
        }
    }

    /// Set zoom using Apple-style display multiplier (0.5x = UltraWide, 1.0x = Wide, 2x/3x/5x...).
    func setZoom(displayFactor: CGFloat, animated: Bool = false) {
        sessionQueue.async { [weak self] in
            guard let self = self, let device = self.currentDevice else { return }
            let rawMin = max(1.0, device.minAvailableVideoZoomFactor)
            let rawMax = min(device.maxAvailableVideoZoomFactor, self.wideBaseZoom * 15.0)
            let targetRaw = max(rawMin, min(rawMax, displayFactor * self.wideBaseZoom))
            let actualDisplay = targetRaw / max(1.0, self.wideBaseZoom)

            do {
                try device.lockForConfiguration()
                if animated {
                    device.cancelVideoZoomRamp()
                    device.ramp(toVideoZoomFactor: targetRaw, withRate: 14.0)
                } else {
                    device.cancelVideoZoomRamp()
                    device.videoZoomFactor = targetRaw
                }
                device.unlockForConfiguration()
                DispatchQueue.main.async {
                    self.displayZoom = actualDisplay
                }
            } catch {}
        }
    }

    /// Tap-to-focus and meter exposure at a normalized device point (0..1, 0..1).
    func focusAndExpose(at devicePoint: CGPoint, lock: Bool = false) {
        sessionQueue.async { [weak self] in
            guard let self = self, let device = self.currentDevice else { return }
            do {
                try device.lockForConfiguration()
                if device.isFocusPointOfInterestSupported {
                    device.focusPointOfInterest = devicePoint
                    let mode: AVCaptureDevice.FocusMode = lock ? .autoFocus : .continuousAutoFocus
                    if device.isFocusModeSupported(mode) {
                        device.focusMode = mode
                    }
                }
                if device.isExposurePointOfInterestSupported {
                    device.exposurePointOfInterest = devicePoint
                    let emode: AVCaptureDevice.ExposureMode = lock ? .autoExpose : .continuousAutoExposure
                    if device.isExposureModeSupported(emode) {
                        device.exposureMode = emode
                    }
                }
                device.isSubjectAreaChangeMonitoringEnabled = !lock
                device.unlockForConfiguration()
                DispatchQueue.main.async {
                    self.isAFAE_Locked = lock
                }
            } catch {}
        }
    }

    func toggleAFAELock() {
        sessionQueue.async { [weak self] in
            guard let self = self, let device = self.currentDevice else { return }
            let nextLock = !self.isAFAE_Locked
            do {
                try device.lockForConfiguration()
                if nextLock {
                    if device.isFocusModeSupported(.locked) { device.focusMode = .locked }
                    if device.isExposureModeSupported(.locked) { device.exposureMode = .locked }
                } else {
                    if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
                    if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
                }
                device.unlockForConfiguration()
                DispatchQueue.main.async {
                    self.isAFAE_Locked = nextLock
                }
            } catch {}
        }
    }

    func setExposureBias(_ bias: Float) {
        sessionQueue.async { [weak self] in
            guard let self = self, let device = self.currentDevice else { return }
            let clamped = max(device.minExposureTargetBias, min(device.maxExposureTargetBias, bias))
            do {
                try device.lockForConfiguration()
                device.setExposureTargetBias(clamped, completionHandler: nil)
                device.unlockForConfiguration()
                DispatchQueue.main.async {
                    self.exposureBias = clamped
                }
            } catch {}
        }
    }

    /// Captures the next high-resolution live camera frame cleanly without photo shutter audio.
    func captureFrame(completion: @escaping (UIImage?, Data?) -> Void) {
        captureLock.lock()
        pendingCaptureCompletion = completion
        captureLock.unlock()
    }

    private func bestDevice(useFront: Bool) -> AVCaptureDevice? {
        if useFront {
            return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
        }
        // Prefer multi-lens virtual devices so 0.5x Ultra-Wide, 1x Wide, and optical Telephoto switch seamlessly!
        let types: [AVCaptureDevice.DeviceType] = [
            .builtInTripleCamera,
            .builtInDualWideCamera,
            .builtInDualCamera,
            .builtInWideAngleCamera,
        ]
        let discovery = AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: .back)
        return discovery.devices.first
    }

    private func configureDeviceCapabilities(_ device: AVCaptureDevice) {
        // Determine what raw videoZoomFactor corresponds to "1.0x" Wide lens
        var base: CGFloat = 1.0
        var hasUltraWide = false
        let switchOvers = device.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat($0.doubleValue) }

        if let firstSub = device.constituentDevices.first, firstSub.deviceType == .builtInUltraWideCamera {
            hasUltraWide = true
            base = switchOvers.first ?? 2.0
        }
        self.wideBaseZoom = base

        let rawMin = max(1.0, device.minAvailableVideoZoomFactor)
        let rawMax = min(device.maxAvailableVideoZoomFactor, base * 15.0)
        let minDisp = rawMin / base
        let maxDisp = max(2.0, rawMax / base)

        var presets: [CGFloat] = []
        if hasUltraWide && minDisp <= 0.55 {
            presets.append(0.5)
        }
        presets.append(1.0)
        if maxDisp >= 2.0 {
            presets.append(2.0)
        }
        // Include optical telephoto switchover (e.g., 3x or 5x) if present
        if switchOvers.count >= 2 {
            let tele = round((switchOvers[1] / base) * 10) / 10
            if tele >= 2.5 && tele <= maxDisp && !presets.contains(tele) {
                presets.append(tele)
            }
        } else if !hasUltraWide, let firstTele = switchOvers.first {
            let tele = round(firstTele * 10) / 10
            if tele >= 2.0 && tele <= maxDisp && !presets.contains(tele) {
                presets.append(tele)
            }
        } else if maxDisp >= 3.0 {
            presets.append(3.0)
        }
        if maxDisp >= 5.0 && !presets.contains(where: { $0 >= 4.5 }) {
            presets.append(5.0)
        }

        do {
            try device.lockForConfiguration()
            // Start cleanly at 1.0x Wide lens
            let startRaw = max(rawMin, min(rawMax, base))
            device.videoZoomFactor = startRaw
            if device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusMode = .continuousAutoFocus
            }
            if device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
            }
            if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                device.whiteBalanceMode = .continuousAutoWhiteBalance
            }
            if device.isLowLightBoostSupported {
                device.automaticallyEnablesLowLightBoostWhenAvailable = true
            }
            if device.isGeometricDistortionCorrectionSupported {
                device.isGeometricDistortionCorrectionEnabled = true
            }
            device.setExposureTargetBias(0.0, completionHandler: nil)
            device.unlockForConfiguration()
        } catch {}

        let minEV = max(-2.5, device.minExposureTargetBias)
        let maxEV = min(2.5, device.maxExposureTargetBias)

        DispatchQueue.main.async {
            self.minDisplayZoom = minDisp
            self.maxDisplayZoom = maxDisp
            self.zoomPresets = presets
            self.displayZoom = 1.0
            self.minExposureBias = minEV
            self.maxExposureBias = maxEV
            self.exposureBias = 0.0
        }
    }

    private func configureAndStart() {
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            if !self.isConfigured {
                self.session.beginConfiguration()
                if self.session.canSetSessionPreset(.hd4K3840x2160) {
                    self.session.sessionPreset = .hd4K3840x2160
                    DispatchQueue.main.async { self.activeResolutionLabel = "4K" }
                } else if self.session.canSetSessionPreset(.hd1920x1080) {
                    self.session.sessionPreset = .hd1920x1080
                    DispatchQueue.main.async { self.activeResolutionLabel = "1080p" }
                } else {
                    self.session.sessionPreset = .high
                    DispatchQueue.main.async { self.activeResolutionLabel = "HD" }
                }

                if let device = self.bestDevice(useFront: false),
                   let input = try? AVCaptureDeviceInput(device: device),
                   self.session.canAddInput(input) {
                    self.session.addInput(input)
                    self.currentDevice = device
                    self.configureDeviceCapabilities(device)
                }

                self.videoOutput.videoSettings = [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
                ]
                self.videoOutput.alwaysDiscardsLateVideoFrames = true
                self.videoOutput.setSampleBufferDelegate(self, queue: self.outputQueue)
                if self.session.canAddOutput(self.videoOutput) {
                    self.session.addOutput(self.videoOutput)
                }
                self.updateConnectionSettings(useFront: false)
                self.session.commitConfiguration()
                self.isConfigured = true
            }
            if !self.session.isRunning {
                self.session.startRunning()
            }
        }
    }

    private func reconfigureInput(useFront: Bool) {
        session.beginConfiguration()
        for input in session.inputs {
            session.removeInput(input)
        }
        if useFront {
            if session.canSetSessionPreset(.hd1920x1080) {
                session.sessionPreset = .hd1920x1080
                DispatchQueue.main.async { self.activeResolutionLabel = "1080p" }
            } else {
                session.sessionPreset = .high
            }
        } else {
            if session.canSetSessionPreset(.hd4K3840x2160) {
                session.sessionPreset = .hd4K3840x2160
                DispatchQueue.main.async { self.activeResolutionLabel = "4K" }
            } else if session.canSetSessionPreset(.hd1920x1080) {
                session.sessionPreset = .hd1920x1080
                DispatchQueue.main.async { self.activeResolutionLabel = "1080p" }
            }
        }
        if let device = bestDevice(useFront: useFront),
           let input = try? AVCaptureDeviceInput(device: device),
           session.canAddInput(input) {
            session.addInput(input)
            currentDevice = device
            configureDeviceCapabilities(device)
        }
        updateConnectionSettings(useFront: useFront)
        session.commitConfiguration()
    }

    private func updateConnectionSettings(useFront: Bool) {
        if let conn = videoOutput.connection(with: .video) {
            if conn.isVideoOrientationSupported {
                conn.videoOrientation = .portrait
            }
            if conn.isVideoMirroringSupported {
                conn.isVideoMirrored = useFront
            }
            if conn.isVideoStabilizationSupported {
                conn.preferredVideoStabilizationMode = .auto
            }
        }
    }

    @discardableResult
    private func setTorchLocked(_ on: Bool) -> Bool {
        guard let device = currentDevice, device.hasTorch else { return false }
        do {
            try device.lockForConfiguration()
            device.torchMode = on ? .on : .off
            device.unlockForConfiguration()
            return on
        } catch {
            return false
        }
    }

    private func currentPhotoOrientation() -> UIImage.Orientation {
        switch UIDevice.current.orientation {
        case .landscapeLeft:
            return isUsingFrontCamera ? .down : .left
        case .landscapeRight:
            return isUsingFrontCamera ? .up : .right
        case .portraitUpsideDown:
            return .down
        default:
            return .up
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        captureLock.lock()
        let cb = pendingCaptureCompletion
        pendingCaptureCompletion = nil
        captureLock.unlock()

        guard let completion = cb,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        autoreleasepool {
            let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
            guard let cgImage = ciContext.createCGImage(ciImage, from: ciImage.extent) else {
                DispatchQueue.main.async { completion(nil, nil) }
                return
            }
            let orient = currentPhotoOrientation()
            let uiImage = UIImage(cgImage: cgImage, scale: 1.0, orientation: orient)
            let jpeg = uiImage.jpegData(compressionQuality: 0.94)
            DispatchQueue.main.async {
                self.lastCapturedImage = uiImage
                completion(uiImage, jpeg)
            }
        }
    }
}

struct CameraPreviewLayerView: UIViewRepresentable {
    let session: AVCaptureSession
    var onTap: ((CGPoint, CGPoint) -> Void)?

    final class PreviewUIView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
        var onTap: ((CGPoint, CGPoint) -> Void)?

        override init(frame: CGRect) {
            super.init(frame: frame)
            let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
            addGestureRecognizer(tap)
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        @objc private func handleTap(_ gr: UITapGestureRecognizer) {
            let viewPt = gr.location(in: self)
            let devicePt = previewLayer.captureDevicePointConverted(fromLayerPoint: viewPt)
            onTap?(viewPt, devicePt)
        }
    }

    func makeUIView(context: Context) -> PreviewUIView {
        let view = PreviewUIView()
        view.backgroundColor = .black
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        view.onTap = onTap
        return view
    }

    func updateUIView(_ uiView: PreviewUIView, context: Context) {
        uiView.previewLayer.frame = uiView.bounds
        uiView.onTap = onTap
    }
}

struct CameraTabView: View {
    @ObservedObject var remote: PCRemoteClient
    @StateObject private var camera = SilentCameraController()

    @State private var destination: PhotoDestination = .pcOnly
    @State private var flashOverlay: Double = 0.0
    @State private var feedbackText: String = ""
    @State private var isSaving: Bool = false

    // Pro controls UI state
    @State private var pinchStartZoom: CGFloat?
    @State private var focusIndicatorPt: CGPoint?
    @State private var showFocusBox: Bool = false
    @State private var showGrid: Bool = true
    @State private var showExposureBar: Bool = false
    @State private var timerSeconds: Int = 0 // 0, 3, 10
    @State private var countdownRemaining: Int = 0

    private func showFeedback(_ msg: String) {
        feedbackText = msg
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.6) {
            if feedbackText == msg { feedbackText = "" }
        }
    }

    private func formatZoom(_ z: CGFloat) -> String {
        if abs(z - round(z)) < 0.06 {
            return String(format: "%.0fx", round(z))
        }
        return String(format: "%.1fx", z)
    }

    private func saveToPhotoLibrary(_ image: UIImage, completion: @escaping (Bool) -> Void) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                DispatchQueue.main.async { completion(false) }
                return
            }
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.creationRequestForAsset(from: image)
            }) { success, _ in
                DispatchQueue.main.async { completion(success) }
            }
        }
    }

    private func triggerShutter() {
        guard !isSaving, countdownRemaining == 0 else { return }
        if timerSeconds > 0 {
            countdownRemaining = timerSeconds
            runCountdown()
        } else {
            takePhotoNow()
        }
    }

    private func runCountdown() {
        guard countdownRemaining > 0 else {
            takePhotoNow()
            return
        }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            if countdownRemaining > 1 {
                countdownRemaining -= 1
                runCountdown()
            } else {
                countdownRemaining = 0
                takePhotoNow()
            }
        }
    }

    private func takePhotoNow() {
        guard !isSaving else { return }
        isSaving = true
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()

        withAnimation(.easeOut(duration: 0.07)) { flashOverlay = 0.6 }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            withAnimation(.easeOut(duration: 0.16)) { flashOverlay = 0.0 }
        }

        camera.captureFrame { image, jpegData in
            guard let img = image, let data = jpegData else {
                isSaving = false
                showFeedback("撮影に失敗しました")
                return
            }

            let dest = destination
            if dest == .pcOnly {
                if !remote.isConnected {
                    isSaving = false
                    showFeedback("PC未接続です（PCレシーバーを起動してください）")
                    return
                }
                remote.sendPhoto(data) { ok in
                    isSaving = false
                    showFeedback(ok ? "✅ PCの photos フォルダに送信しました！" : "PC送信エラー")
                }
            } else if dest == .phoneOnly {
                saveToPhotoLibrary(img) { ok in
                    isSaving = false
                    showFeedback(ok ? "✅ iPhoneの写真アプリに保存しました！" : "写真への保存許可が必要です")
                }
            } else {
                var pcDone = !remote.isConnected
                var phoneDone = false
                var pcOK = false
                var phoneOK = false

                func finishIfReady() {
                    guard pcDone && phoneDone else { return }
                    isSaving = false
                    if pcOK && phoneOK {
                        showFeedback("✅ PC送信＆iPhone保存 完了！")
                    } else if phoneOK {
                        showFeedback("✅ iPhoneに保存（PC未接続）")
                    } else if pcOK {
                        showFeedback("✅ PC送信完了（写真アプリ未許可）")
                    } else {
                        showFeedback("保存に失敗しました")
                    }
                }

                if remote.isConnected {
                    remote.sendPhoto(data) { ok in
                        pcOK = ok
                        pcDone = true
                        finishIfReady()
                    }
                }
                saveToPhotoLibrary(img) { ok in
                    phoneOK = ok
                    phoneDone = true
                    finishIfReady()
                }
            }
        }
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if camera.permissionGranted {
                CameraPreviewLayerView(session: camera.session) { viewPt, devicePt in
                    camera.focusAndExpose(at: devicePt, lock: false)
                    focusIndicatorPt = viewPt
                    withAnimation(.easeOut(duration: 0.15)) { showFocusBox = true }
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                        withAnimation(.easeOut(duration: 0.35)) { showFocusBox = false }
                    }
                }
                .ignoresSafeArea(edges: .top)
                .gesture(
                    MagnificationGesture()
                        .onChanged { scale in
                            if pinchStartZoom == nil {
                                pinchStartZoom = camera.displayZoom
                            }
                            let base = pinchStartZoom ?? camera.displayZoom
                            camera.setZoom(displayFactor: base * scale, animated: false)
                        }
                        .onEnded { _ in
                            pinchStartZoom = nil
                        }
                )

                // Rule-of-thirds 3x3 grid overlay
                if showGrid {
                    GeometryReader { geo in
                        Path { p in
                            let w = geo.size.width
                            let h = geo.size.height
                            p.move(to: CGPoint(x: w / 3, y: 0)); p.addLine(to: CGPoint(x: w / 3, y: h))
                            p.move(to: CGPoint(x: 2 * w / 3, y: 0)); p.addLine(to: CGPoint(x: 2 * w / 3, y: h))
                            p.move(to: CGPoint(x: 0, y: h / 3)); p.addLine(to: CGPoint(x: w, y: h / 3))
                            p.move(to: CGPoint(x: 0, y: 2 * h / 3)); p.addLine(to: CGPoint(x: w, y: 2 * h / 3))
                        }
                        .stroke(Color.white.opacity(0.22), lineWidth: 0.7)
                    }
                    .allowsHitTesting(false)
                }

                // Apple-style yellow tap-to-focus box
                if showFocusBox, let pt = focusIndicatorPt {
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(Color.yellow, lineWidth: 1.8)
                        .frame(width: 72, height: 72)
                        .position(pt)
                        .allowsHitTesting(false)
                }
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "camera.fill")
                        .font(.largeTitle)
                        .foregroundColor(.gray)
                    Text("カメラへのアクセスを許可してください\n（設定 → 自作アプリ → カメラ）")
                        .font(.subheadline)
                        .foregroundColor(.gray)
                        .multilineTextAlignment(.center)
                }
            }

            // Countdown display
            if countdownRemaining > 0 {
                Text("\(countdownRemaining)")
                    .font(.system(size: 88, weight: .bold, design: .rounded))
                    .foregroundColor(.white)
                    .shadow(color: .black.opacity(0.7), radius: 12)
            }

            Color.white
                .opacity(flashOverlay)
                .ignoresSafeArea()
                .allowsHitTesting(false)

            VStack {
                // Top Pro Control Bar
                HStack(spacing: 8) {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(remote.isConnected ? Color.green : Color.orange)
                            .frame(width: 7, height: 7)
                        Text("\(camera.activeResolutionLabel) · \(formatZoom(camera.displayZoom))")
                            .font(.caption2.weight(.bold))
                            .foregroundColor(.white)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.black.opacity(0.58))
                    .cornerRadius(12)

                    Spacer()

                    // Timer cycle button (OFF -> 3s -> 10s)
                    Button(action: {
                        timerSeconds = (timerSeconds == 0) ? 3 : (timerSeconds == 3 ? 10 : 0)
                    }) {
                        HStack(spacing: 3) {
                            Image(systemName: "timer")
                            if timerSeconds > 0 {
                                Text("\(timerSeconds)s")
                            }
                        }
                        .font(.caption2.weight(.bold))
                        .foregroundColor(timerSeconds > 0 ? .yellow : .white)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 7)
                        .background(Color.black.opacity(0.55))
                        .cornerRadius(14)
                    }

                    // Exposure bar toggle
                    Button(action: { showExposureBar.toggle() }) {
                        Image(systemName: "sun.max.fill")
                            .font(.caption)
                            .foregroundColor((showExposureBar || abs(camera.exposureBias) > 0.05) ? .yellow : .white)
                            .padding(8)
                            .background(Color.black.opacity(0.55))
                            .clipShape(Circle())
                    }

                    // Grid toggle
                    Button(action: { showGrid.toggle() }) {
                        Image(systemName: "grid")
                            .font(.caption)
                            .foregroundColor(showGrid ? .yellow : .white)
                            .padding(8)
                            .background(Color.black.opacity(0.55))
                            .clipShape(Circle())
                    }

                    // AE/AF Lock
                    Button(action: { camera.toggleAFAELock() }) {
                        Text("AE/AF")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(camera.isAFAE_Locked ? .black : .white)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 7)
                            .background(camera.isAFAE_Locked ? Color.yellow : Color.black.opacity(0.55))
                            .cornerRadius(12)
                    }

                    if !camera.isUsingFrontCamera {
                        Button(action: { camera.toggleTorch() }) {
                            Image(systemName: camera.isTorchOn ? "bolt.fill" : "bolt.slash.fill")
                                .font(.caption)
                                .foregroundColor(camera.isTorchOn ? .yellow : .white)
                                .padding(8)
                                .background(Color.black.opacity(0.55))
                                .clipShape(Circle())
                        }
                    }

                    Button(action: { camera.toggleCamera() }) {
                        Image(systemName: "arrow.triangle.2.circlepath.camera.fill")
                            .font(.caption)
                            .foregroundColor(.white)
                            .padding(8)
                            .background(Color.black.opacity(0.55))
                            .clipShape(Circle())
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 8)

                // Exposure slider (when expanded)
                if showExposureBar {
                    HStack(spacing: 10) {
                        Image(systemName: "sun.min")
                            .foregroundColor(.yellow)
                        Slider(
                            value: Binding(
                                get: { camera.exposureBias },
                                set: { camera.setExposureBias($0) }
                            ),
                            in: camera.minExposureBias...camera.maxExposureBias
                        )
                        .tint(.yellow)
                        Text(String(format: "%+.1f", camera.exposureBias))
                            .font(.caption2.monospacedDigit().weight(.bold))
                            .foregroundColor(.yellow)
                            .frame(width: 34)
                        Button("0") { camera.setExposureBias(0) }
                            .font(.caption2.weight(.bold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(Color.white.opacity(0.18))
                            .foregroundColor(.white)
                            .cornerRadius(6)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Color.black.opacity(0.65))
                    .cornerRadius(12)
                    .padding(.horizontal, 14)
                    .padding(.top, 4)
                }

                if !feedbackText.isEmpty {
                    Text(feedbackText)
                        .font(.caption.weight(.bold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(Color.black.opacity(0.78))
                        .foregroundColor(.green)
                        .cornerRadius(12)
                        .padding(.top, 4)
                }

                Spacer()

                // Apple-style Optical/Digital Zoom Preset Pills + Fine Slider
                VStack(spacing: 8) {
                    HStack(spacing: 10) {
                        ForEach(camera.zoomPresets, id: \.self) { z in
                            let isActive = abs(camera.displayZoom - z) < (z < 1.0 ? 0.15 : 0.25)
                            Button(action: {
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                camera.setZoom(displayFactor: z, animated: true)
                            }) {
                                Text(formatZoom(z))
                                    .font(.system(size: 12, weight: .bold))
                                    .frame(width: 38, height: 38)
                                    .background(isActive ? Color.yellow : Color.black.opacity(0.55))
                                    .foregroundColor(isActive ? .black : .white)
                                    .clipShape(Circle())
                                    .overlay(
                                        Circle().stroke(Color.white.opacity(isActive ? 0 : 0.25), lineWidth: 1)
                                    )
                            }
                        }
                    }

                    // Fine continuous zoom slider (0.5x .. 15x)
                    HStack(spacing: 8) {
                        Text(formatZoom(camera.minDisplayZoom))
                            .font(.caption2.monospacedDigit())
                            .foregroundColor(.white.opacity(0.75))
                        Slider(
                            value: Binding(
                                get: { camera.displayZoom },
                                set: { camera.setZoom(displayFactor: $0, animated: false) }
                            ),
                            in: camera.minDisplayZoom...max(camera.minDisplayZoom + 0.5, camera.maxDisplayZoom)
                        )
                        .tint(.yellow)
                        Text(formatZoom(camera.maxDisplayZoom))
                            .font(.caption2.monospacedDigit())
                            .foregroundColor(.white.opacity(0.75))
                    }
                    .padding(.horizontal, 20)
                }
                .padding(.bottom, 6)

                // Bottom Destination Picker + Shutter Bar
                VStack(spacing: 10) {
                    Picker("保存先", selection: $destination) {
                        ForEach(PhotoDestination.allCases, id: \.self) { d in
                            Text(d.rawValue).tag(d)
                        }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 16)

                    HStack {
                        Group {
                            if let thumb = camera.lastCapturedImage {
                                Image(uiImage: thumb)
                                    .resizable()
                                    .aspectRatio(contentMode: .fill)
                                    .frame(width: 50, height: 50)
                                    .clipShape(RoundedRectangle(cornerRadius: 10))
                                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.white.opacity(0.6), lineWidth: 1.5))
                            } else {
                                RoundedRectangle(cornerRadius: 10)
                                    .fill(Color.white.opacity(0.12))
                                    .frame(width: 50, height: 50)
                            }
                        }

                        Spacer()

                        Button(action: triggerShutter) {
                            ZStack {
                                Circle()
                                    .stroke(Color.white, lineWidth: 4)
                                    .frame(width: 72, height: 72)
                                Circle()
                                    .fill((isSaving || countdownRemaining > 0) ? Color.yellow : Color.white)
                                    .frame(width: 58, height: 58)
                            }
                        }
                        .disabled(!camera.permissionGranted || isSaving)

                        Spacer()

                        VStack(spacing: 2) {
                            Image(systemName: "speaker.slash.fill")
                                .foregroundColor(.green)
                            Text("静音")
                                .font(.caption2.weight(.semibold))
                                .foregroundColor(.white.opacity(0.85))
                        }
                        .frame(width: 50)
                    }
                    .padding(.horizontal, 24)
                }
                .padding(.vertical, 12)
                .background(Color.black.opacity(0.68))
            }
        }
        .onAppear { camera.start() }
        .onDisappear { camera.stop() }
    }
}
