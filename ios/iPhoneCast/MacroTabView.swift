import SwiftUI
import UIKit

struct MacroTabView: View {
    @ObservedObject var remote: PCRemoteClient

    @State private var selectedId: String = "iphone-rapid-tap"
    @State private var draft = MacroPreset(
        id: "iphone-rapid-tap",
        name: "📱 高速タップ連打",
        target: "iphone",
        type: "rapid",
        holdMs: 30,
        intervalMs: 50,
        delaySec: 3,
        count: 0
    )
    @State private var settingSlideEnd: Bool = false
    @State private var notice: String = ""

    private var isPhoneTarget: Bool {
        draft.target != "pc"
    }

    private func loadSelected() {
        if let found = remote.presets.first(where: { $0.id == selectedId }) {
            draft = found
        } else if let first = remote.presets.first {
            selectedId = first.id
            draft = first
        }
    }

    private func saveDraft() {
        var list = remote.presets
        if let idx = list.firstIndex(where: { $0.id == draft.id }) {
            list[idx] = draft
        } else {
            list.append(draft)
        }
        selectedId = draft.id
        remote.savePresets(list)
        showNotice("プリセットを保存しました")
    }

    private func createNewPreset() {
        let newP = MacroPreset(
            id: UUID().uuidString,
            name: "📱 マクロ \(remote.presets.count + 1)",
            target: "iphone",
            type: "rapid",
            holdMs: 30,
            intervalMs: 60,
            delaySec: 3,
            count: 0
        )
        var list = remote.presets
        list.append(newP)
        selectedId = newP.id
        draft = newP
        remote.savePresets(list)
        showNotice("新しいスマホマクロを追加しました")
    }

    private func deleteSelected() {
        guard remote.presets.count > 1 else { return }
        let list = remote.presets.filter { $0.id != draft.id }
        remote.savePresets(list)
        if let first = list.first {
            selectedId = first.id
            draft = first
        }
        showNotice("削除しました")
    }

    private func showNotice(_ msg: String) {
        notice = msg
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
            if notice == msg { notice = "" }
        }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 13) {
                // Header
                HStack {
                    Text(isPhoneTarget ? "⚡ スマホ用マクロ (Bluetooth)" : "⚡ PC用マクロ")
                        .font(.title3.weight(.bold))
                        .foregroundColor(.white)
                    Spacer()
                    Circle()
                        .fill(remote.isConnected ? Color.green : Color.orange)
                        .frame(width: 9, height: 9)
                    Text(remote.isConnected ? "PC連携OK" : "PC未接続")
                        .font(.caption)
                        .foregroundColor(.gray)
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)

                // Active Macro / Error Banner
                if remote.macroRunning {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("🔥 \(remote.activeMacroName)")
                                .font(.subheadline.weight(.bold))
                                .foregroundColor(.white)
                            Text("実行回数: \(remote.cycleCount)回（PC画面の赤ボタンでも停止可能）")
                                .font(.caption2)
                                .foregroundColor(.white.opacity(0.85))
                        }
                        Spacer()
                        Button(action: {
                            UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
                            remote.stopMacro()
                        }) {
                            Text("⏹ 停止")
                                .font(.subheadline.weight(.bold))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .background(Color.black.opacity(0.35))
                                .foregroundColor(.white)
                                .cornerRadius(10)
                        }
                    }
                    .padding(14)
                    .background(Color.red.opacity(0.88))
                    .cornerRadius(14)
                    .padding(.horizontal, 16)
                } else if !remote.macroError.isEmpty {
                    Text("⚠️ \(remote.macroError)")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(Color.orange.opacity(0.14))
                        .cornerRadius(10)
                        .padding(.horizontal, 16)
                }

                // Preset Selector Row
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("プリセット")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(.gray)
                        Spacer()
                        Button(action: createNewPreset) {
                            Label("新規作成", systemImage: "plus.circle.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundColor(.blue)
                        }
                    }
                    .padding(.horizontal, 16)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(remote.presets) { p in
                                Button(action: {
                                    selectedId = p.id
                                    draft = p
                                }) {
                                    Text(p.name)
                                        .font(.caption.weight(.semibold))
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 8)
                                        .background(selectedId == p.id ? Color.blue : Color.white.opacity(0.09))
                                        .foregroundColor(.white)
                                        .cornerRadius(10)
                                }
                            }
                        }
                        .padding(.horizontal, 16)
                    }
                }

                // Editor Card
                VStack(alignment: .leading, spacing: 13) {
                    HStack {
                        TextField("マクロ名", text: $draft.name)
                            .textFieldStyle(.plain)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(Color.white.opacity(0.08))
                            .foregroundColor(.white)
                            .cornerRadius(8)

                        if remote.presets.count > 1 {
                            Button(action: deleteSelected) {
                                Image(systemName: "trash")
                                    .foregroundColor(.red.opacity(0.85))
                                    .padding(8)
                                    .background(Color.white.opacity(0.07))
                                    .cornerRadius(8)
                            }
                        }
                    }

                    // Target Toggle (iPhone default vs PC)
                    Picker("対象", selection: $draft.target) {
                        Text("📱 iPhone (Bluetooth)").tag("iphone")
                        Text("🖥 Windows PC").tag("pc")
                    }
                    .pickerStyle(.segmented)

                    if isPhoneTarget {
                        Text("※「実行スタート」後、カウントダウン中に動かしたいゲームやアプリを開いて丸カーソルを合わせておくと自動操作が始まります（AssistiveTouch ON・橋AIは停止）")
                            .font(.caption2)
                            .foregroundColor(.gray)
                    }

                    // Type Picker
                    Picker("種類", selection: $draft.type) {
                        Text("⚡ 連打/長押し").tag("rapid")
                        Text("👆 スライド").tag("slide")
                        Text("📜 スクロール").tag("scroll")
                    }
                    .pickerStyle(.segmented)

                    if draft.type == "rapid" {
                        rapidEditor
                    } else if draft.type == "slide" {
                        slideEditor
                    } else {
                        scrollEditor
                    }

                    // Countdown before start (crucial for switching to target iPhone app!)
                    if isPhoneTarget {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("開始前の待機カウントダウン")
                                    .font(.caption)
                                    .foregroundColor(.gray)
                                Spacer()
                                Text(draft.delaySec == 0 ? "すぐ開始" : "\(draft.delaySec) 秒後に開始")
                                    .font(.caption.weight(.bold))
                                    .foregroundColor(.cyan)
                            }
                            HStack(spacing: 6) {
                                ForEach([0, 3, 5, 10], id: \.self) { sec in
                                    Button(action: { draft.delaySec = sec }) {
                                        Text(sec == 0 ? "0秒" : "\(sec)秒")
                                            .font(.caption2.weight(.semibold))
                                            .frame(maxWidth: .infinity)
                                            .padding(.vertical, 6)
                                            .background(draft.delaySec == sec ? Color.cyan.opacity(0.8) : Color.white.opacity(0.08))
                                            .foregroundColor(draft.delaySec == sec ? .black : .white)
                                            .cornerRadius(8)
                                    }
                                }
                            }
                        }
                    }

                    // Count Selector
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("繰り返し回数")
                                .font(.caption)
                                .foregroundColor(.gray)
                            Spacer()
                            Text(draft.count == 0 ? "無限（停止するまで）" : "\(draft.count) 回")
                                .font(.caption.weight(.bold))
                                .foregroundColor(.white)
                        }
                        HStack(spacing: 6) {
                            ForEach([0, 10, 50, 100, 500], id: \.self) { c in
                                Button(action: { draft.count = c }) {
                                    Text(c == 0 ? "無限" : "\(c)回")
                                        .font(.caption2.weight(.semibold))
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 6)
                                        .background(draft.count == c ? Color.blue : Color.white.opacity(0.08))
                                        .foregroundColor(.white)
                                        .cornerRadius(8)
                                }
                            }
                        }
                    }

                    // Start / Stop + Save Buttons
                    HStack(spacing: 10) {
                        Button(action: {
                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                            if remote.macroRunning {
                                remote.stopMacro()
                            } else {
                                saveDraft()
                                remote.startMacro(draft)
                            }
                        }) {
                            HStack {
                                Image(systemName: remote.macroRunning ? "stop.fill" : "play.fill")
                                Text(remote.macroRunning ? "停止" : "実行スタート")
                            }
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(remote.macroRunning ? Color.red : Color.green)
                            .foregroundColor(.black)
                            .cornerRadius(12)
                        }
                        .disabled(!remote.isConnected)

                        Button(action: saveDraft) {
                            Image(systemName: "square.and.arrow.down")
                                .font(.headline)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 12)
                                .background(Color.white.opacity(0.12))
                                .foregroundColor(.white)
                                .cornerRadius(12)
                        }
                    }

                    if !notice.isEmpty {
                        Text(notice)
                            .font(.caption)
                            .foregroundColor(.green)
                    }
                }
                .padding(16)
                .background(Color.white.opacity(0.06))
                .cornerRadius(16)
                .padding(.horizontal, 16)
                .padding(.bottom, 20)
            }
        }
        .background(Color(red: 0.06, green: 0.08, blue: 0.13).ignoresSafeArea())
        .onAppear { loadSelected() }
    }

    // MARK: - Rapid Tap / Long-Press Editor
    private var rapidEditor: some View {
        VStack(alignment: .leading, spacing: 12) {
            if isPhoneTarget {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("1回の押し時間（長押し対応）")
                            .font(.caption)
                            .foregroundColor(.gray)
                        Spacer()
                        Text(draft.holdMs <= 45 ? "\(draft.holdMs) ms（タップ）" : "\(draft.holdMs) ms（長押し）")
                            .font(.caption.weight(.bold))
                            .foregroundColor(.white)
                    }
                    Slider(
                        value: Binding(
                            get: { Double(draft.holdMs) },
                            set: { draft.holdMs = Int($0) }
                        ),
                        in: 25...1500,
                        step: 5
                    )
                    .tint(.cyan)
                }

                VStack(alignment: .leading, spacing: 4) {
                    let cycle = max(45, draft.holdMs + draft.intervalMs)
                    let cps = 1000.0 / Double(cycle)
                    HStack {
                        Text("次のタップまでの間隔")
                            .font(.caption)
                            .foregroundColor(.gray)
                        Spacer()
                        Text(String(format: "%d ms（約 %.1f 回/秒）", draft.intervalMs, cps))
                            .font(.caption.weight(.bold))
                            .foregroundColor(.white)
                    }
                    Slider(
                        value: Binding(
                            get: { Double(draft.intervalMs) },
                            set: { draft.intervalMs = Int($0) }
                        ),
                        in: 25...2000,
                        step: 5
                    )
                    .tint(.blue)
                }
            } else {
                Picker("動作", selection: $draft.action) {
                    Text("左クリック").tag("left")
                    Text("右クリック").tag("right")
                    Text("Space").tag("space")
                    Text("Enter").tag("enter")
                }
                .pickerStyle(.segmented)

                if draft.action == "left" || draft.action == "right" {
                    Picker("位置", selection: $draft.mode) {
                        Text("現在カーソル").tag("cursor")
                        Text("指定座標").tag("point")
                    }
                    .pickerStyle(.segmented)

                    if draft.mode == "point" {
                        HStack(spacing: 8) {
                            Text(String(format: "(%.0f%%, %.0f%%)", draft.nx * 100, draft.ny * 100))
                                .font(.caption.weight(.semibold))
                                .foregroundColor(.green)
                            Spacer()
                            Button("🎯 PC操作の座標") {
                                draft.nx = remote.pickedNX
                                draft.ny = remote.pickedNY
                            }
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color.blue.opacity(0.35))
                            .foregroundColor(.white)
                            .cornerRadius(8)
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 4) {
                    let cps = 1000.0 / Double(max(15, draft.intervalMs))
                    HStack {
                        Text("連打間隔")
                            .font(.caption)
                            .foregroundColor(.gray)
                        Spacer()
                        Text(String(format: "%d ms（約 %.1f 回/秒）", draft.intervalMs, cps))
                            .font(.caption.weight(.bold))
                            .foregroundColor(.white)
                    }
                    Slider(
                        value: Binding(
                            get: { Double(draft.intervalMs) },
                            set: { draft.intervalMs = Int($0) }
                        ),
                        in: 15...1000,
                        step: 5
                    )
                    .tint(.blue)
                }
            }
        }
    }

    // MARK: - Slide / Swipe Editor
    private var slideEditor: some View {
        VStack(alignment: .leading, spacing: 11) {
            // Quick direction presets
            HStack(spacing: 6) {
                dirBtn("↑ 上へ") { draft.nx1 = 0.5; draft.ny1 = 0.75; draft.nx2 = 0.5; draft.ny2 = 0.25 }
                dirBtn("↓ 下へ") { draft.nx1 = 0.5; draft.ny1 = 0.25; draft.nx2 = 0.5; draft.ny2 = 0.75 }
                dirBtn("← 左へ") { draft.nx1 = 0.75; draft.ny1 = 0.5; draft.nx2 = 0.25; draft.ny2 = 0.5 }
                dirBtn("→ 右へ") { draft.nx1 = 0.25; draft.ny1 = 0.5; draft.nx2 = 0.75; draft.ny2 = 0.5 }
            }

            HStack {
                Text("スワイプ方向＆距離（A→Bをタップ調整）")
                    .font(.caption2)
                    .foregroundColor(.gray)
                Spacer()
                Picker("", selection: $settingSlideEnd) {
                    Text("始点 A").tag(false)
                    Text("終点 B").tag(true)
                }
                .pickerStyle(.segmented)
                .frame(width: 135)
            }

            GeometryReader { geo in
                ZStack {
                    if !isPhoneTarget, let img = remote.screenImage {
                        Image(uiImage: img)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: geo.size.width, height: geo.size.height)
                            .clipped()
                            .opacity(0.45)
                    } else {
                        Color.black.opacity(0.55)
                    }

                    let p1 = CGPoint(x: CGFloat(draft.nx1) * geo.size.width, y: CGFloat(draft.ny1) * geo.size.height)
                    let p2 = CGPoint(x: CGFloat(draft.nx2) * geo.size.width, y: CGFloat(draft.ny2) * geo.size.height)

                    Path { path in
                        path.move(to: p1)
                        path.addLine(to: p2)
                    }
                    .stroke(Color.cyan, style: StrokeStyle(lineWidth: 3, dash: [6, 4]))

                    Circle().fill(Color.green).frame(width: 18, height: 18).position(p1)
                    Text("A").font(.system(size: 10, weight: .bold)).foregroundColor(.black).position(p1)

                    Circle().fill(Color.orange).frame(width: 18, height: 18).position(p2)
                    Text("B").font(.system(size: 10, weight: .bold)).foregroundColor(.black).position(p2)

                    Color.clear
                        .contentShape(Rectangle())
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onChanged { val in
                                    let nx = max(0.05, min(0.95, Double(val.location.x / max(1, geo.size.width))))
                                    let ny = max(0.05, min(0.95, Double(val.location.y / max(1, geo.size.height))))
                                    if settingSlideEnd {
                                        draft.nx2 = nx
                                        draft.ny2 = ny
                                    } else {
                                        draft.nx1 = nx
                                        draft.ny1 = ny
                                    }
                                }
                        )
                }
                .cornerRadius(10)
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.white.opacity(0.2), lineWidth: 1))
            }
            .frame(height: 145)

            Toggle("往復スライド（A → B → A）", isOn: $draft.roundTrip)
                .font(.caption)
                .foregroundColor(.white)
                .tint(.blue)

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("スライド速度（移動時間）")
                        .font(.caption)
                        .foregroundColor(.gray)
                    Spacer()
                    Text("\(draft.durationMs) ms")
                        .font(.caption.weight(.bold))
                        .foregroundColor(.white)
                }
                Slider(
                    value: Binding(
                        get: { Double(draft.durationMs) },
                        set: { draft.durationMs = Int($0) }
                    ),
                    in: 100...1500,
                    step: 20
                )
                .tint(.cyan)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("次のスライドまでの待機")
                        .font(.caption)
                        .foregroundColor(.gray)
                    Spacer()
                    Text("\(draft.intervalMs) ms")
                        .font(.caption.weight(.bold))
                        .foregroundColor(.white)
                }
                Slider(
                    value: Binding(
                        get: { Double(draft.intervalMs) },
                        set: { draft.intervalMs = Int($0) }
                    ),
                    in: 60...5000,
                    step: 50
                )
                .tint(.blue)
            }
        }
    }

    private func dirBtn(_ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.caption2.weight(.semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .background(Color.white.opacity(0.1))
                .foregroundColor(.white)
                .cornerRadius(8)
        }
    }

    // MARK: - Scroll Editor
    private var scrollEditor: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("方向", selection: $draft.direction) {
                Text("▼ 下へスクロール").tag("down")
                Text("▲ 上へスクロール").tag("up")
            }
            .pickerStyle(.segmented)

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("1回のスクロール量")
                        .font(.caption)
                        .foregroundColor(.gray)
                    Spacer()
                    Text("\(draft.amount)")
                        .font(.caption.weight(.bold))
                        .foregroundColor(.white)
                }
                Slider(
                    value: Binding(
                        get: { Double(draft.amount) },
                        set: { draft.amount = Int($0) }
                    ),
                    in: 1...10,
                    step: 1
                )
                .tint(.blue)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("間隔")
                        .font(.caption)
                        .foregroundColor(.gray)
                    Spacer()
                    Text("\(draft.intervalMs) ms")
                        .font(.caption.weight(.bold))
                        .foregroundColor(.white)
                }
                Slider(
                    value: Binding(
                        get: { Double(draft.intervalMs) },
                        set: { draft.intervalMs = Int($0) }
                    ),
                    in: 50...3000,
                    step: 50
                )
                .tint(.blue)
            }
        }
    }
}
