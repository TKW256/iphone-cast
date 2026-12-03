import Foundation
import Network

final class StreamClient {
    static let pktH264: UInt8 = 0x01
    static let pktMeta: UInt8 = 0x02

    // Fallback Tailscale IP for networks where Bonjour / local LAN discovery is blocked (e.g. eduroam, 4G/5G)
    private static let fallbackHost = "100.77.67.35"
    private static let streamPort: UInt16 = 55888

    private let queue = DispatchQueue(label: "iphonecast.network.queue", qos: .userInteractive)
    private var browser: NWBrowser?
    private var connection: NWConnection?
    private var lastEndpoint: NWEndpoint?
    private var fallbackWorkItem: DispatchWorkItem?
    private var isConnected: Bool = false
    private var isStopped: Bool = false
    private var inFlight: Int = 0
    private let maxInFlight: Int = 6
    private var recvBuffer = Data()

    var onConnected: (() -> Void)?
    var onConfigReceived: ((EncoderConfig) -> Void)?
    var onFrameDropped: (() -> Void)?

    func start() {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.isStopped = false
            self.startDiscoveryWithFallback()
        }
    }

    func stop() {
        queue.sync {
            isStopped = true
            isConnected = false
            fallbackWorkItem?.cancel()
            fallbackWorkItem = nil
            connection?.cancel()
            connection = nil
            browser?.cancel()
            browser = nil
            lastEndpoint = nil
            recvBuffer.removeAll()
        }
    }

    func sendVideo(annexB: Data, isKeyframe: Bool) {
        queue.async { [weak self] in
            guard let self = self, self.isConnected, let conn = self.connection else { return }
            if self.inFlight >= self.maxInFlight && !isKeyframe {
                self.onFrameDropped?()
                return
            }
            self.sendFramed(type: StreamClient.pktH264, payload: annexB, on: conn)
        }
    }

    func sendOrientation(_ orientation: Int) {
        let json = "{\"orientation\":\(orientation)}"
        guard let payload = json.data(using: .utf8) else { return }
        queue.async { [weak self] in
            guard let self = self, self.isConnected, let conn = self.connection else { return }
            self.sendFramed(type: StreamClient.pktMeta, payload: payload, on: conn)
        }
    }

    private func sendFramed(type: UInt8, payload: Data, on conn: NWConnection) {
        var length = UInt32(payload.count).bigEndian
        var packet = Data(capacity: 5 + payload.count)
        packet.append(type)
        withUnsafeBytes(of: &length) { packet.append(contentsOf: $0) }
        packet.append(payload)

        inFlight += 1
        conn.send(content: packet, completion: .contentProcessed { [weak self] err in
            guard let self = self else { return }
            self.inFlight = max(0, self.inFlight - 1)
            if err != nil && !self.isStopped && self.connection === conn {
                self.handleDisconnect()
            }
        })
    }

    private func startDiscoveryWithFallback() {
        fallbackWorkItem?.cancel()
        fallbackWorkItem = nil
        startBrowser()

        // If Bonjour doesn't find a LAN PC within 1.2s (eduroam / 4G / 5G), connect via Tailscale directly!
        let item = DispatchWorkItem { [weak self] in
            guard let self = self, !self.isStopped, self.connection == nil else { return }
            self.connectTailscaleFallback()
        }
        fallbackWorkItem = item
        queue.asyncAfter(deadline: .now() + 1.2, execute: item)
    }

    private func connectTailscaleFallback() {
        let port = NWEndpoint.Port(rawValue: StreamClient.streamPort) ?? NWEndpoint.Port(integerLiteral: 55888)
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(StreamClient.fallbackHost), port: port)
        connect(to: endpoint)
    }

    private func startBrowser() {
        browser?.cancel()
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        let descriptor = NWBrowser.Descriptor.bonjour(type: "_iphonecast._tcp", domain: nil)
        let b = NWBrowser(for: descriptor, using: params)

        b.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self = self, !self.isStopped else { return }
            guard let first = results.first else { return }
            self.lastEndpoint = first.endpoint
            if self.connection == nil {
                self.fallbackWorkItem?.cancel()
                self.fallbackWorkItem = nil
                self.connect(to: first.endpoint)
            }
        }

        b.stateUpdateHandler = { [weak self] state in
            guard let self = self, !self.isStopped else { return }
            if case .failed = state {
                self.queue.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                    guard let self = self, !self.isStopped, self.connection == nil else { return }
                    self.connectTailscaleFallback()
                }
            }
        }

        browser = b
        b.start(queue: queue)
    }

    private func connect(to endpoint: NWEndpoint) {
        connection?.cancel()
        recvBuffer.removeAll()
        inFlight = 0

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
                self.isConnected = true
                self.inFlight = 0
                self.readLoop(conn)
                self.onConnected?()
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
        conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, error in
            guard let self = self, !self.isStopped else { return }
            if let data = data, !data.isEmpty {
                self.recvBuffer.append(data)
                self.parseConfigLines()
            }
            if isComplete || error != nil {
                if self.connection === conn {
                    self.handleDisconnect()
                }
                return
            }
            if self.isConnected && self.connection === conn {
                self.readLoop(conn)
            }
        }
    }

    private func parseConfigLines() {
        let newline = Data([0x0A])
        while let range = recvBuffer.range(of: newline) {
            let lineData = recvBuffer.subdata(in: 0..<range.lowerBound)
            recvBuffer.removeSubrange(0..<range.upperBound)
            guard let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else { continue }
            var cfg = EncoderConfig()
            if let v = obj["max_dim"] as? Int { cfg.maxDim = v }
            if let v = obj["fps"] as? Int { cfg.fps = v }
            if let v = obj["bitrate"] as? Int { cfg.bitrate = v }
            onConfigReceived?(cfg)
        }
    }

    private func handleDisconnect() {
        isConnected = false
        connection?.cancel()
        connection = nil
        inFlight = 0
        recvBuffer.removeAll()

        guard !isStopped else { return }
        queue.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self = self, !self.isStopped, self.connection == nil else { return }
            self.startDiscoveryWithFallback()
        }
    }
}
