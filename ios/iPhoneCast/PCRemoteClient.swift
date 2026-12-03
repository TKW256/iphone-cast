import Foundation
import Network
import UIKit

struct MacroPreset: Identifiable, Equatable {
    var id: String
    var name: String
    var target: String = "iphone" // "iphone" (BLE) or "pc"
    var type: String // "rapid", "slide", "scroll"

    // Rapid tap/click options
    var mode: String = "cursor" // "cursor" or "point" (PC)
    var nx: Double = 0.5
    var ny: Double = 0.5
    var action: String = "left" // "left", "right", "space", "enter"
    var holdMs: Int = 30 // press duration for iPhone tap/long-press

    // Slide options
    var nx1: Double = 0.5
    var ny1: Double = 0.72
    var nx2: Double = 0.5
    var ny2: Double = 0.28
    var durationMs: Int = 260
    var roundTrip: Bool = false

    // Scroll options
    var direction: String = "down" // "down", "up"
    var amount: Int = 3

    // Common timing
    var intervalMs: Int = 50
    var delaySec: Int = 3 // countdown before start on iPhone
    var count: Int = 0 // 0 = infinite

    func toDict() -> [String: Any] {
        var d: [String: Any] = [
            "id": id,
            "name": name,
            "target": target,
            "type": type,
            "interval_ms": intervalMs,
            "delay_sec": delaySec,
            "count": count,
        ]
        switch type {
        case "rapid":
            d["mode"] = mode
            d["nx"] = nx
            d["ny"] = ny
            d["action"] = action
            d["hold_ms"] = holdMs
        case "slide":
            d["nx1"] = nx1
            d["ny1"] = ny1
            d["nx2"] = nx2
            d["ny2"] = ny2
            d["duration_ms"] = durationMs
            d["round_trip"] = roundTrip
        case "scroll":
            d["direction"] = direction
            d["amount"] = amount
        default:
            break
        }
        return d
    }

    static func fromDict(_ d: [String: Any]) -> MacroPreset {
        var p = MacroPreset(
            id: (d["id"] as? String) ?? UUID().uuidString,
            name: (d["name"] as? String) ?? "マクロ",
            target: (d["target"] as? String) ?? "iphone",
            type: (d["type"] as? String) ?? "rapid"
        )
        if let v = d["mode"] as? String { p.mode = v }
        if let v = d["nx"] as? Double { p.nx = v }
        if let v = d["ny"] as? Double { p.ny = v }
        if let v = d["action"] as? String { p.action = v }
        if let v = d["hold_ms"] as? Int { p.holdMs = v }
        if let v = d["nx1"] as? Double { p.nx1 = v }
        if let v = d["ny1"] as? Double { p.ny1 = v }
        if let v = d["nx2"] as? Double { p.nx2 = v }
        if let v = d["ny2"] as? Double { p.ny2 = v }
        if let v = d["duration_ms"] as? Int { p.durationMs = v }
        if let v = d["round_trip"] as? Bool { p.roundTrip = v }
        if let v = d["direction"] as? String { p.direction = v }
        if let v = d["amount"] as? Int { p.amount = v }
        if let v = d["interval_ms"] as? Int { p.intervalMs = v }
        if let v = d["delay_sec"] as? Int { p.delaySec = v }
        if let v = d["count"] as? Int { p.count = v }
        return p
    }
}

final class PCRemoteClient: ObservableObject {
    static let pktPCFrame: UInt8 = 0x10
    static let pktPCStatus: UInt8 = 0x11
    static let pktCmd: UInt8 = 0x20
    static let pktPhoto: UInt8 = 0x21
    static let ctrlPort: UInt16 = 55889

    private static let keyRemoteIP = "iphonecast_remote_host_ip"
    private static let keyConnMode = "iphonecast_connection_mode"

    @Published var isConnected: Bool = false
    @Published var hostName: String = ""
    @Published var activeRoute: String = ""
    @Published var statusText: String = "同じWi-FiのWindows PCを探しています..."
    @Published var remoteHostIP: String = UserDefaults.standard.string(forKey: "iphonecast_remote_host_ip") ?? ""
    @Published var connectionMode: String = UserDefaults.standard.string(forKey: "iphonecast_connection_mode") ?? "auto" // "auto" or "direct"
    @Published var screenImage: UIImage?
    @Published var screenWidth: Int = 1920
    @Published var screenHeight: Int = 1080
    @Published var macroRunning: Bool = false
    @Published var activeMacroName: String = ""
    @Published var macroError: String = ""
    @Published var cycleCount: Int = 0
    @Published var cursorNX: Double = 0.5
    @Published var cursorNY: Double = 0.5
    @Published var pickedNX: Double = 0.5
    @Published var pickedNY: Double = 0.5
    @Published var lastPhotoSaved: String = ""
    @Published var presets: [MacroPreset] = [
        MacroPreset(id: "iphone-rapid-tap", name: "📱 高速タップ連打", target: "iphone", type: "rapid", holdMs: 30, intervalMs: 50, delaySec: 3, count: 0),
        MacroPreset(id: "iphone-swipe-up", name: "📱 上スワイプ繰り返し", target: "iphone", type: "slide", nx1: 0.5, ny1: 0.72, nx2: 0.5, ny2: 0.28, durationMs: 260, roundTrip: false, intervalMs: 2500, delaySec: 3, count: 0),
        MacroPreset(id: "iphone-slide-roundtrip", name: "📱 左右往復スライド", target: "iphone", type: "slide", nx1: 0.25, ny1: 0.50, nx2: 0.75, ny2: 0.50, durationMs: 300, roundTrip: true, intervalMs: 200, delaySec: 3, count: 0),
        MacroPreset(id: "iphone-auto-scroll", name: "📱 自動スクロール (下)", target: "iphone", type: "scroll", direction: "down", amount: 3, intervalMs: 450, delaySec: 3, count: 0),
    ]

    private let queue = DispatchQueue(label: "iphonecast.ctrl.queue", qos: .userInteractive)
    private var browser: NWBrowser?
    private var connection: NWConnection?
    private var lastEndpoint: NWEndpoint?
    private var recvBuffer = Data()
    private var isStopped = false
    private var desiredStreamEnabled = false
    private var desiredFps = 20
    private var desiredQuality = 62
    private var desiredMaxW = 960
    private var savedIPOnQueue: String = UserDefaults.standard.string(forKey: "iphonecast_remote_host_ip") ?? ""
    private var savedModeOnQueue: String = UserDefaults.standard.string(forKey: "iphonecast_connection_mode") ?? "auto"
    private var fallbackWorkItem: DispatchWorkItem?

    func start() {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.isStopped = false
            self.startConnectingOnQueue()
        }
    }

    func updateRemoteSettings(ip: String, mode: String) {
        let cleanIP = ip.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanMode = (mode == "direct") ? "direct" : "auto"
        UserDefaults.standard.set(cleanIP, forKey: PCRemoteClient.keyRemoteIP)
        UserDefaults.standard.set(cleanMode, forKey: PCRemoteClient.keyConnMode)
        DispatchQueue.main.async {
            self.remoteHostIP = cleanIP
            self.connectionMode = cleanMode
        }
        queue.async { [weak self] in
            guard let self = self else { return }
            self.savedIPOnQueue = cleanIP
            self.savedModeOnQueue = cleanMode
            self.reconnectOnQueue()
        }
    }

    func reconnect() {
        queue.async { [weak self] in
            self?.reconnectOnQueue()
        }
    }

    private func reconnectOnQueue() {
        fallbackWorkItem?.cancel()
        fallbackWorkItem = nil
        connection?.cancel()
        connection = nil
        browser?.cancel()
        browser = nil
        lastEndpoint = nil
        recvBuffer.removeAll()
        DispatchQueue.main.async {
            self.isConnected = false
            self.activeRoute = ""
            self.statusText = "PCへ接続中..."
        }
        startConnectingOnQueue()
    }

    func stop() {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.isStopped = true
            self.fallbackWorkItem?.cancel()
            self.fallbackWorkItem = nil
            self.connection?.cancel()
            self.connection = nil
            self.browser?.cancel()
            self.browser = nil
            self.recvBuffer.removeAll()
            DispatchQueue.main.async {
                self.isConnected = false
                self.activeRoute = ""
            }
        }
    }

    // MARK: - Commands to PC

    func setStream(enabled: Bool, fps: Int = 20, quality: Int = 62, maxW: Int = 960) {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.desiredStreamEnabled = enabled
            self.desiredFps = fps
            self.desiredQuality = quality
            self.desiredMaxW = maxW
            self.sendCommandOnQueue([
                "cmd": "stream",
                "enabled": enabled,
                "fps": fps,
                "quality": quality,
                "max_w": maxW,
            ])
        }
    }

    func click(nx: Double, ny: Double, button: String = "left", double: Bool = false) {
        sendCommand(["cmd": "click", "nx": nx, "ny": ny, "button": button, "double": double])
    }

    func clickAtCursor(button: String = "left", double: Bool = false) {
        sendCommand(["cmd": "click", "button": button, "double": double])
    }

    func mouseDown(nx: Double, ny: Double, button: String = "left") {
        sendCommand(["cmd": "mouse_down", "nx": nx, "ny": ny, "button": button])
    }

    func mouseMove(nx: Double, ny: Double) {
        sendCommand(["cmd": "mouse_move", "nx": nx, "ny": ny])
    }

    func mouseUp(nx: Double, ny: Double, button: String = "left") {
        sendCommand(["cmd": "mouse_up", "nx": nx, "ny": ny, "button": button])
    }

    func moveRel(dx: Double, dy: Double) {
        sendCommand(["cmd": "move_rel", "dx": dx, "dy": dy])
    }

    func scroll(delta: Int) {
        sendCommand(["cmd": "scroll", "delta": delta])
    }

    func typeText(_ text: String) {
        guard !text.isEmpty else { return }
        sendCommand(["cmd": "type_text", "text": text])
    }

    func sendKey(_ key: String) {
        sendCommand(["cmd": "key", "key": key])
    }

    func startMacro(_ preset: MacroPreset) {
        sendCommand(["cmd": "macro_start", "config": preset.toDict()])
    }

    func stopMacro() {
        sendCommand(["cmd": "macro_stop"])
    }

    func savePresets(_ list: [MacroPreset]) {
        DispatchQueue.main.async {
            self.presets = list
        }
        sendCommand(["cmd": "macro_save_presets", "presets": list.map { $0.toDict() }])
    }

    func requestCursor() {
        sendCommand(["cmd": "get_cursor"])
    }

    func sendPhoto(_ jpegData: Data, completion: ((Bool) -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self = self, let conn = self.connection else {
                DispatchQueue.main.async { completion?(false) }
                return
            }
            self.sendFramed(type: PCRemoteClient.pktPhoto, payload: jpegData, on: conn) { ok in
                DispatchQueue.main.async { completion?(ok) }
            }
        }
    }

    private func sendCommand(_ dict: [String: Any]) {
        queue.async { [weak self] in
            self?.sendCommandOnQueue(dict)
        }
    }

    private func sendCommandOnQueue(_ dict: [String: Any]) {
        guard let conn = connection,
              let data = try? JSONSerialization.data(withJSONObject: dict) else { return }
        sendFramed(type: PCRemoteClient.pktCmd, payload: data, on: conn, completion: nil)
    }

    private func sendFramed(type: UInt8, payload: Data, on conn: NWConnection, completion: ((Bool) -> Void)?) {
        var length = UInt32(payload.count).bigEndian
        var packet = Data(capacity: 5 + payload.count)
        packet.append(type)
        withUnsafeBytes(of: &length) { packet.append(contentsOf: $0) }
        packet.append(payload)

        conn.send(content: packet, completion: .contentProcessed { err in
            completion?(err == nil)
        })
    }

    // MARK: - Bonjour & Tailscale Direct TCP Lifecycle

    private func startConnectingOnQueue() {
        fallbackWorkItem?.cancel()
        fallbackWorkItem = nil
        guard !isStopped else { return }

        if savedModeOnQueue == "direct", !savedIPOnQueue.isEmpty {
            connectDirectIP(savedIPOnQueue)
            return
        }

        // Auto mode: try local Bonjour first, fall back to Tailscale IP after 1.6s if away from home
        startBrowser()
        if !savedIPOnQueue.isEmpty {
            let ip = savedIPOnQueue
            let item = DispatchWorkItem { [weak self] in
                guard let self = self, !self.isStopped, self.connection == nil else { return }
                self.connectDirectIP(ip)
            }
            fallbackWorkItem = item
            queue.asyncAfter(deadline: .now() + 1.6, execute: item)
        }
    }

    private func connectDirectIP(_ ip: String) {
        let port = NWEndpoint.Port(rawValue: PCRemoteClient.ctrlPort) ?? NWEndpoint.Port(integerLiteral: 55889)
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(ip), port: port)
        connect(to: endpoint, routeLabel: "🌐 Tailscale (\(ip))")
    }

    private func startBrowser() {
        browser?.cancel()
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        let b = NWBrowser(for: .bonjour(type: "_iphonecast-ctrl._tcp", domain: nil), using: params)

        b.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self = self, !self.isStopped else { return }
            guard let first = results.first else {
                DispatchQueue.main.async {
                    if !self.isConnected {
                        self.statusText = self.savedIPOnQueue.isEmpty
                            ? "Windows PCで「iPhone画面共有を起動.bat」を開いてください"
                            : "Wi-Fi探索中 → 見つからなければ Tailscale (\(self.savedIPOnQueue)) へ接続します"
                    }
                }
                return
            }
            self.lastEndpoint = first.endpoint
            if self.connection == nil {
                self.fallbackWorkItem?.cancel()
                self.fallbackWorkItem = nil
                self.connect(to: first.endpoint, routeLabel: "🏠 ローカルWi-Fi")
            }
        }

        b.stateUpdateHandler = { [weak self] state in
            guard let self = self, !self.isStopped else { return }
            if case .failed = state {
                self.queue.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                    guard let self = self, !self.isStopped else { return }
                    self.startConnectingOnQueue()
                }
            }
        }

        browser = b
        b.start(queue: queue)
    }

    private func connect(to endpoint: NWEndpoint, routeLabel: String) {
        connection?.cancel()
        recvBuffer.removeAll()

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 6
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 10
        tcp.keepaliveInterval = 5
        tcp.keepaliveCount = 3
        let params = NWParameters(tls: nil, tcp: tcp)
        params.includePeerToPeer = true

        let conn = NWConnection(to: endpoint, using: params)
        conn.stateUpdateHandler = { [weak self] state in
            guard let self = self, !self.isStopped else { return }
            switch state {
            case .ready:
                self.fallbackWorkItem?.cancel()
                self.fallbackWorkItem = nil
                DispatchQueue.main.async {
                    self.isConnected = true
                    self.activeRoute = routeLabel
                    self.statusText = "接続中 (\(routeLabel))"
                }
                self.readLoop(conn)
                if self.desiredStreamEnabled {
                    self.sendCommandOnQueue([
                        "cmd": "stream",
                        "enabled": true,
                        "fps": self.desiredFps,
                        "quality": self.desiredQuality,
                        "max_w": self.desiredMaxW,
                    ])
                }
            case .failed, .cancelled:
                if self.connection === conn {
                    self.handleDisconnect()
                }
            default:
                break
            }
        }

        connection = conn
        conn.start(queue: queue)
    }

    private func readLoop(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 131072) { [weak self] data, _, isComplete, error in
            guard let self = self, !self.isStopped else { return }
            if let data = data, !data.isEmpty {
                self.recvBuffer.append(data)
                self.processBuffer()
            }
            if isComplete || error != nil {
                self.handleDisconnect()
                return
            }
            if self.connection === conn {
                self.readLoop(conn)
            }
        }
    }

    private func processBuffer() {
        while recvBuffer.count >= 5 {
            let pktType = recvBuffer[recvBuffer.startIndex]
            let b0 = UInt32(recvBuffer[recvBuffer.startIndex + 1])
            let b1 = UInt32(recvBuffer[recvBuffer.startIndex + 2])
            let b2 = UInt32(recvBuffer[recvBuffer.startIndex + 3])
            let b3 = UInt32(recvBuffer[recvBuffer.startIndex + 4])
            let length = Int((b0 << 24) | (b1 << 16) | (b2 << 8) | b3)

            if length < 0 || length > 16 * 1024 * 1024 {
                handleDisconnect()
                return
            }
            if recvBuffer.count < 5 + length {
                return
            }

            let payload = recvBuffer.subdata(in: 5..<(5 + length))
            recvBuffer.removeSubrange(0..<(5 + length))

            if pktType == PCRemoteClient.pktPCFrame {
                if let img = UIImage(data: payload) {
                    DispatchQueue.main.async {
                        self.screenImage = img
                    }
                }
            } else if pktType == PCRemoteClient.pktPCStatus {
                handleStatusJSON(payload)
            }
        }
    }

    private func handleStatusJSON(_ data: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        DispatchQueue.main.async {
            if let h = obj["host"] as? String {
                self.hostName = h
                self.statusText = "接続中: \(h)"
            }
            if let w = obj["screen_w"] as? Int { self.screenWidth = w }
            if let h = obj["screen_h"] as? Int { self.screenHeight = h }
            if let r = obj["macro_running"] as? Bool { self.macroRunning = r }
            if let n = obj["active_macro"] as? String { self.activeMacroName = n }
            if let e = obj["macro_error"] as? String { self.macroError = e }
            if let c = obj["cycle_count"] as? Int { self.cycleCount = c }
            if let cx = obj["cursor_nx"] as? Double { self.cursorNX = cx }
            if let cy = obj["cursor_ny"] as? Double { self.cursorNY = cy }
            if let saved = obj["photo_saved"] as? String { self.lastPhotoSaved = saved }
            if let arr = obj["presets"] as? [[String: Any]], !arr.isEmpty {
                self.presets = arr.map { MacroPreset.fromDict($0) }
            }
        }
    }

    private func handleDisconnect() {
        connection?.cancel()
        connection = nil
        recvBuffer.removeAll()
        DispatchQueue.main.async {
            self.isConnected = false
            self.activeRoute = ""
            self.macroRunning = false
            self.statusText = "PCと再接続しています..."
        }
        guard !isStopped else { return }
        queue.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self = self, !self.isStopped, self.connection == nil else { return }
            self.startConnectingOnQueue()
        }
    }
}
