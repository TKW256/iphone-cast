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

    let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "iphonecast.camera.session")
    private let outputQueue = DispatchQueue(label: "iphonecast.camera.output", qos: .userInteractive)
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private var videoOutput = AVCaptureVideoDataOutput()
    private var currentDevice: AVCaptureDevice?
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

    /// Captures the next high-resolution live camera frame cleanly without triggering photo shutter audio.
    func captureFrame(completion: @escaping (UIImage?, Data?) -> Void) {
        captureLock.lock()
        pendingCaptureCompletion = completion
        captureLock.unlock()
    }

    private func configureAndStart() {
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            if !self.isConfigured {
                self.session.beginConfiguration()
                if self.session.canSetSessionPreset(.hd4K3840x2160) {
                    self.session.sessionPreset = .hd4K3840x2160
                } else if self.session.canSetSessionPreset(.hd1920x1080) {
                    self.session.sessionPreset = .hd1920x1080
                } else {
                    self.session.sessionPreset = .high
                }

                if let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
                   let input = try? AVCaptureDeviceInput(device: device),
                   self.session.canAddInput(input) {
                    self.session.addInput(input)
                    self.currentDevice = device
                }

                self.videoOutput.videoSettings = [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
                ]
                self.videoOutput.alwaysDiscardsLateVideoFrames = true
                self.videoOutput.setSampleBufferDelegate(self, queue: self.outputQueue)
                if self.session.canAddOutput(self.videoOutput) {
                    self.session.addOutput(self.videoOutput)
                }
                self.updateConnectionOrientation(useFront: false)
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
        let pos: AVCaptureDevice.Position = useFront ? .front : .back
        if useFront {
            if session.canSetSessionPreset(.hd1920x1080) {
                session.sessionPreset = .hd1920x1080
            } else {
                session.sessionPreset = .high
            }
        } else {
            if session.canSetSessionPreset(.hd4K3840x2160) {
                session.sessionPreset = .hd4K3840x2160
            } else if session.canSetSessionPreset(.hd1920x1080) {
                session.sessionPreset = .hd1920x1080
            }
        }
        if let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: pos),
           let input = try? AVCaptureDeviceInput(device: device),
           session.canAddInput(input) {
            session.addInput(input)
            currentDevice = device
        }
        updateConnectionOrientation(useFront: useFront)
        session.commitConfiguration()
    }

    private func updateConnectionOrientation(useFront: Bool) {
        if let conn = videoOutput.connection(with: .video) {
            if conn.isVideoOrientationSupported {
                conn.videoOrientation = .portrait
            }
            if conn.isVideoMirroringSupported {
                conn.isVideoMirrored = useFront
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
            let uiImage = UIImage(cgImage: cgImage)
            let jpeg = uiImage.jpegData(compressionQuality: 0.92)
            DispatchQueue.main.async {
                self.lastCapturedImage = uiImage
                completion(uiImage, jpeg)
            }
        }
    }
}

struct CameraPreviewLayerView: UIViewRepresentable {
    let session: AVCaptureSession

    final class PreviewUIView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }

    func makeUIView(context: Context) -> PreviewUIView {
        let view = PreviewUIView()
        view.backgroundColor = .black
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        return view
    }

    func updateUIView(_ uiView: PreviewUIView, context: Context) {
        uiView.previewLayer.frame = uiView.bounds
    }
}

struct CameraTabView: View {
    @ObservedObject var remote: PCRemoteClient
    @StateObject private var camera = SilentCameraController()

    @State private var destination: PhotoDestination = .pcOnly
    @State private var flashOverlay: Double = 0.0
    @State private var feedbackText: String = ""
    @State private var isSaving: Bool = false

    private func showFeedback(_ msg: String) {
        feedbackText = msg
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.8) {
            if feedbackText == msg { feedbackText = "" }
        }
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

    private func takePhoto() {
        guard !isSaving else { return }
        isSaving = true
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()

        // Visual shutter flash feedback (silent!)
        withAnimation(.easeOut(duration: 0.08)) { flashOverlay = 0.65 }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.09) {
            withAnimation(.easeOut(duration: 0.18)) { flashOverlay = 0.0 }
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
                CameraPreviewLayerView(session: camera.session)
                    .ignoresSafeArea(edges: .top)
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

            Color.white
                .opacity(flashOverlay)
                .ignoresSafeArea()
                .allowsHitTesting(false)

            VStack {
                // Top controls
                HStack(spacing: 10) {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(remote.isConnected ? Color.green : Color.orange)
                            .frame(width: 8, height: 8)
                        Text(remote.isConnected ? "PC接続OK" : "PC未接続")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(.white)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.black.opacity(0.55))
                    .cornerRadius(12)

                    Spacer()

                    if !camera.isUsingFrontCamera {
                        Button(action: { camera.toggleTorch() }) {
                            Image(systemName: camera.isTorchOn ? "bolt.fill" : "bolt.slash.fill")
                                .foregroundColor(camera.isTorchOn ? .yellow : .white)
                                .padding(10)
                                .background(Color.black.opacity(0.55))
                                .clipShape(Circle())
                        }
                    }

                    Button(action: { camera.toggleCamera() }) {
                        Image(systemName: "arrow.triangle.2.circlepath.camera.fill")
                            .foregroundColor(.white)
                            .padding(10)
                            .background(Color.black.opacity(0.55))
                            .clipShape(Circle())
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)

                if !feedbackText.isEmpty {
                    Text(feedbackText)
                        .font(.caption.weight(.bold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Color.black.opacity(0.75))
                        .foregroundColor(.green)
                        .cornerRadius(12)
                        .padding(.top, 6)
                }

                Spacer()

                // Bottom Destination Picker + Shutter Bar
                VStack(spacing: 12) {
                    Picker("保存先", selection: $destination) {
                        ForEach(PhotoDestination.allCases, id: \.self) { d in
                            Text(d.rawValue).tag(d)
                        }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 16)

                    HStack {
                        // Thumbnail of last shot
                        Group {
                            if let thumb = camera.lastCapturedImage {
                                Image(uiImage: thumb)
                                    .resizable()
                                    .aspectRatio(contentMode: .fill)
                                    .frame(width: 52, height: 52)
                                    .clipShape(RoundedRectangle(cornerRadius: 10))
                                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.white.opacity(0.6), lineWidth: 1.5))
                            } else {
                                RoundedRectangle(cornerRadius: 10)
                                    .fill(Color.white.opacity(0.12))
                                    .frame(width: 52, height: 52)
                            }
                        }

                        Spacer()

                        // Silent Shutter Button
                        Button(action: takePhoto) {
                            ZStack {
                                Circle()
                                    .stroke(Color.white, lineWidth: 4)
                                    .frame(width: 74, height: 74)
                                Circle()
                                    .fill(isSaving ? Color.gray : Color.white)
                                    .frame(width: 60, height: 60)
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
                        .frame(width: 52)
                    }
                    .padding(.horizontal, 24)
                }
                .padding(.vertical, 14)
                .background(Color.black.opacity(0.62))
            }
        }
        .onAppear { camera.start() }
        .onDisappear { camera.stop() }
    }
}
