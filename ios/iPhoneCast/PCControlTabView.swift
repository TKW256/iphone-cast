import SwiftUI
import UIKit

enum TouchControlMode: String, CaseIterable {
    case tapDrag = "タップ"
    case rightClick = "右クリック"
    case trackpad = "パッド"
    case pickCoord = "座標取得"
}

struct PCControlTabView: View {
    @ObservedObject var remote: PCRemoteClient

    @State private var mode: TouchControlMode = .tapDrag
    @State private var qualityPreset: Int = 0 // 0=標準20fps, 1=高速30fps, 2=高画質
    @State private var inputText: String = ""
    @State private var isDraggingMouse: Bool = false
    @State private var dragStartPt: CGPoint?
    @State private var lastTrackpadPt: CGPoint?
    @State private var toastMsg: String = ""

    private func applyStreamSettings() {
        switch qualityPreset {
        case 1:
            remote.setStream(enabled: true, fps: 30, quality: 52, maxW: 800)
        case 2:
            remote.setStream(enabled: true, fps: 15, quality: 78, maxW: 1280)
        case 3:
            remote.setStream(enabled: true, fps: 10, quality: 42, maxW: 640)
        default:
            remote.setStream(enabled: true, fps: 20, quality: 62, maxW: 960)
        }
    }

    private func fittedRect(for imageSize: CGSize, in container: CGSize) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0, container.width > 0, container.height > 0 else {
            return CGRect(origin: .zero, size: container)
        }
        let scale = min(container.width / imageSize.width, container.height / imageSize.height)
        let w = imageSize.width * scale
        let h = imageSize.height * scale
        return CGRect(x: (container.width - w) / 2, y: (container.height - h) / 2, width: w, height: h)
    }

    private func normalizedPoint(for loc: CGPoint, in rect: CGRect) -> (Double, Double) {
        let nx = max(0.0, min(1.0, Double((loc.x - rect.minX) / max(1, rect.width))))
        let ny = max(0.0, min(1.0, Double((loc.y - rect.minY) / max(1, rect.height))))
        return (nx, ny)
    }

    private func showToast(_ msg: String) {
        toastMsg = msg
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            if toastMsg == msg { toastMsg = "" }
        }
    }

    var body: some View {
        VStack(spacing: 8) {
            // Top bar: status + quality + macro emergency stop
            HStack(spacing: 8) {
                Circle()
                    .fill(remote.isConnected ? Color.green : Color.orange)
                    .frame(width: 9, height: 9)
                Text(remote.isConnected ? "PC: \(remote.hostName.isEmpty ? "接続中" : remote.hostName)" : "PC検索中...")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.white)
                    .lineLimit(1)

                Spacer()

                if remote.macroRunning {
                    Button(action: { remote.stopMacro() }) {
                        Text("⏹ マクロ停止")
                            .font(.caption2.weight(.bold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.red)
                            .foregroundColor(.white)
                            .cornerRadius(8)
                    }
                }

                Picker("画質", selection: $qualityPreset) {
                    Text("標準").tag(0)
                    Text("30fps").tag(1)
                    Text("高画質").tag(2)
                    Text("省通信").tag(3)
                }
                .pickerStyle(.segmented)
                .frame(width: 195)
                .onChange(of: qualityPreset) { _ in applyStreamSettings() }
            }
            .padding(.horizontal, 12)
            .padding(.top, 6)

            // Mode selector bar
            HStack(spacing: 6) {
                ForEach(TouchControlMode.allCases, id: \.self) { m in
                    Button(action: { mode = m }) {
                        Text(m.rawValue)
                            .font(.caption.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .background(mode == m ? Color.blue : Color.white.opacity(0.09))
                            .foregroundColor(.white)
                            .cornerRadius(8)
                    }
                }
            }
            .padding(.horizontal, 12)

            // Interactive PC Screen Canvas
            GeometryReader { geo in
                ZStack {
                    Color.black.cornerRadius(12)

                    if let img = remote.screenImage {
                        let rect = fittedRect(for: img.size, in: geo.size)
                        Image(uiImage: img)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: geo.size.width, height: geo.size.height)
                            .cornerRadius(10)

                        if mode == .pickCoord {
                            let cx = rect.minX + CGFloat(remote.pickedNX) * rect.width
                            let cy = rect.minY + CGFloat(remote.pickedNY) * rect.height
                            Circle()
                                .stroke(Color.green, lineWidth: 2.5)
                                .frame(width: 26, height: 26)
                                .position(x: cx, y: cy)
                            Circle()
                                .fill(Color.green)
                                .frame(width: 6, height: 6)
                                .position(x: cx, y: cy)
                        }

                        Color.clear
                            .contentShape(Rectangle())
                            .gesture(
                                DragGesture(minimumDistance: 0)
                                    .onChanged { value in
                                        switch mode {
                                        case .tapDrag:
                                            if dragStartPt == nil {
                                                dragStartPt = value.startLocation
                                            }
                                            let dist = hypot(
                                                value.location.x - value.startLocation.x,
                                                value.location.y - value.startLocation.y
                                            )
                                            let (nx, ny) = normalizedPoint(for: value.location, in: rect)
                                            if !isDraggingMouse && dist > 10 {
                                                isDraggingMouse = true
                                                let (sx, sy) = normalizedPoint(for: value.startLocation, in: rect)
                                                remote.mouseDown(nx: sx, ny: sy, button: "left")
                                            }
                                            if isDraggingMouse {
                                                remote.mouseMove(nx: nx, ny: ny)
                                            }

                                        case .trackpad:
                                            if let prev = lastTrackpadPt {
                                                let dx = Double(value.location.x - prev.x) * 2.4
                                                let dy = Double(value.location.y - prev.y) * 2.4
                                                remote.moveRel(dx: dx, dy: dy)
                                            }
                                            lastTrackpadPt = value.location

                                        case .pickCoord:
                                            let (nx, ny) = normalizedPoint(for: value.location, in: rect)
                                            remote.pickedNX = nx
                                            remote.pickedNY = ny

                                        case .rightClick:
                                            break
                                        }
                                    }
                                    .onEnded { value in
                                        let (nx, ny) = normalizedPoint(for: value.location, in: rect)
                                        let dist = hypot(
                                            value.location.x - value.startLocation.x,
                                            value.location.y - value.startLocation.y
                                        )
                                        switch mode {
                                        case .tapDrag:
                                            if isDraggingMouse {
                                                remote.mouseUp(nx: nx, ny: ny, button: "left")
                                            } else {
                                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                                remote.click(nx: nx, ny: ny, button: "left", double: false)
                                            }
                                            isDraggingMouse = false
                                            dragStartPt = nil

                                        case .rightClick:
                                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                                            remote.click(nx: nx, ny: ny, button: "right", double: false)

                                        case .trackpad:
                                            if dist < 8 {
                                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                                remote.clickAtCursor(button: "left", double: false)
                                            }
                                            lastTrackpadPt = nil

                                        case .pickCoord:
                                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                                            remote.pickedNX = nx
                                            remote.pickedNY = ny
                                            showToast(String(format: "座標 (%.0f%%, %.0f%%) を保存しました", nx * 100, ny * 100))
                                        }
                                    }
                            )
                    } else {
                        VStack(spacing: 10) {
                            ProgressView()
                                .tint(.white)
                            Text(remote.isConnected ? "PC画面を読み込み中..." : "Windows PCで「iPhone画面共有を起動.bat」を開いてください")
                                .font(.caption)
                                .foregroundColor(.gray)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 24)
                        }
                    }

                    if !toastMsg.isEmpty {
                        VStack {
                            Text(toastMsg)
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(Color.black.opacity(0.78))
                                .foregroundColor(.green)
                                .cornerRadius(10)
                                .padding(.top, 8)
                            Spacer()
                        }
                    }
                }
            }
            .padding(.horizontal, 10)

            // Action strip: Double click + Scroll + Media
            HStack(spacing: 6) {
                quickBtn("Wクリック") { remote.clickAtCursor(button: "left", double: true) }
                quickBtn("右クリック") { remote.clickAtCursor(button: "right", double: false) }
                quickBtn("▲ 上") { remote.scroll(delta: 4) }
                quickBtn("▼ 下") { remote.scroll(delta: -4) }
                quickBtn("🔊+") { remote.sendKey("vol_up") }
                quickBtn("🔉-") { remote.sendKey("vol_down") }
                quickBtn("⏯") { remote.sendKey("play_pause") }
            }
            .padding(.horizontal, 10)

            // Japanese / Emoji Text Input Bar -> PC
            HStack(spacing: 6) {
                TextField("PCへ入力（日本語・絵文字OK）", text: $inputText)
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(Color.white.opacity(0.1))
                    .foregroundColor(.white)
                    .cornerRadius(8)
                    .submitLabel(.send)
                    .onSubmit { sendTypedText() }

                Button(action: sendTypedText) {
                    Text("送信")
                        .font(.caption.weight(.bold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(Color.blue)
                        .foregroundColor(.white)
                        .cornerRadius(8)
                }
            }
            .padding(.horizontal, 10)

            // Keyboard shortcut strip
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    quickBtn("Enter") { remote.sendKey("enter") }
                    quickBtn("⌫ 削除") { remote.sendKey("backspace") }
                    quickBtn("Esc") { remote.sendKey("esc") }
                    quickBtn("コピー") { remote.sendKey("copy") }
                    quickBtn("貼付") { remote.sendKey("paste") }
                    quickBtn("戻す") { remote.sendKey("undo") }
                    quickBtn("タブ閉") { remote.sendKey("close_tab") }
                    quickBtn("切替") { remote.sendKey("alt_tab") }
                    quickBtn("デスクトップ") { remote.sendKey("win_d") }
                }
                .padding(.horizontal, 10)
            }
            .padding(.bottom, 6)
        }
        .background(Color(red: 0.06, green: 0.08, blue: 0.13).ignoresSafeArea())
        .onAppear { applyStreamSettings() }
        .onDisappear { remote.setStream(enabled: false) }
    }

    private func sendTypedText() {
        let txt = inputText
        guard !txt.isEmpty else { return }
        remote.typeText(txt)
        inputText = ""
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    private func quickBtn(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            action()
        }) {
            Text(title)
                .font(.caption2.weight(.semibold))
                .padding(.horizontal, 9)
                .padding(.vertical, 7)
                .background(Color.white.opacity(0.1))
                .foregroundColor(.white)
                .cornerRadius(8)
        }
    }
}
