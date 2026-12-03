import Network
import ReplayKit
import SwiftUI

final class PCBrowserModel: ObservableObject {
    @Published var discoveredHosts: [String] = []
    @Published var statusMessage: String = "同じWi-FiのWindows PCを探しています..."

    private var browser: NWBrowser?
    private let queue = DispatchQueue(label: "iphonecast.app.browser")

    func start() {
        stop()
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        let descriptor = NWBrowser.Descriptor.bonjour(type: "_iphonecast._tcp", domain: nil)
        let browser = NWBrowser(for: descriptor, using: params)

        browser.stateUpdateHandler = { [weak self] state in
            DispatchQueue.main.async {
                switch state {
                case .ready:
                    if self?.discoveredHosts.isEmpty == true {
                        self?.statusMessage = "Windows PCで「iPhone画面共有を起動.bat」を開いてください"
                    }
                case .failed(let err):
                    self?.statusMessage = "検索エラー: \(err.localizedDescription)"
                default:
                    break
                }
            }
        }

        browser.browseResultsChangedHandler = { [weak self] results, _ in
            var names: [String] = []
            for r in results {
                if case let .service(name: name, type: _, domain: _, interface: _) = r.endpoint {
                    names.append(name)
                }
            }
            names.sort()
            DispatchQueue.main.async {
                self?.discoveredHosts = names
                if let first = names.first {
                    self?.statusMessage = "PC発見済み: \(first)"
                } else {
                    self?.statusMessage = "Windows PCで「iPhone画面共有を起動.bat」を開いてください"
                }
            }
        }

        self.browser = browser
        browser.start(queue: queue)
    }

    func stop() {
        browser?.cancel()
        browser = nil
    }
}

struct BroadcastPickerView: UIViewRepresentable {
    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let picker = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 88, height: 88))
        // Compute dynamically so Sideloadly / AltStore bundle ID rewriting never breaks it!
        if let appBundleID = Bundle.main.bundleIdentifier {
            picker.preferredExtension = appBundleID + ".BroadcastUpload"
        }
        picker.showsMicrophoneButton = false

        for subview in picker.subviews {
            if let button = subview as? UIButton {
                button.imageView?.tintColor = .white
                button.contentHorizontalAlignment = .fill
                button.contentVerticalAlignment = .fill
            }
        }
        return picker
    }

    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {}
}

struct ContentView: View {
    @StateObject private var pcBrowser = PCBrowserModel()

    private var isPCFound: Bool {
        !pcBrowser.discoveredHosts.isEmpty
    }

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Color(red: 0.06, green: 0.08, blue: 0.13), Color(red: 0.10, green: 0.13, blue: 0.21)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()

            VStack(spacing: 24) {
                VStack(spacing: 6) {
                    Text("iPhoneCast")
                        .font(.system(size: 32, weight: .bold, design: .rounded))
                        .foregroundColor(.white)
                    Text("ローカルWi-Fi 最大120fps 超低遅延ミラーリング")
                        .font(.subheadline)
                        .foregroundColor(.gray)
                }
                .padding(.top, 24)

                // PC discovery status card
                HStack(spacing: 12) {
                    Circle()
                        .fill(isPCFound ? Color.green : Color.orange)
                        .frame(width: 12, height: 12)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(isPCFound ? "Windows PC 接続準備OK" : "PCを検索中...")
                            .font(.headline)
                            .foregroundColor(.white)
                        Text(pcBrowser.statusMessage)
                            .font(.caption)
                            .foregroundColor(.gray)
                            .lineLimit(2)
                    }
                    Spacer()
                    Button(action: { pcBrowser.start() }) {
                        Image(systemName: "arrow.clockwise")
                            .foregroundColor(.white.opacity(0.85))
                            .padding(8)
                            .background(Color.white.opacity(0.1))
                            .clipShape(Circle())
                    }
                }
                .padding(16)
                .background(Color.white.opacity(0.07))
                .cornerRadius(16)
                .padding(.horizontal, 20)

                Spacer()

                // Big Broadcast Picker button
                VStack(spacing: 16) {
                    ZStack {
                        Circle()
                            .fill(
                                LinearGradient(
                                    colors: isPCFound
                                        ? [Color(red: 0.20, green: 0.55, blue: 1.0), Color(red: 0.18, green: 0.82, blue: 0.56)]
                                        : [Color(red: 0.28, green: 0.34, blue: 0.48), Color(red: 0.22, green: 0.27, blue: 0.38)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .frame(width: 136, height: 136)
                            .shadow(color: (isPCFound ? Color.blue : Color.black).opacity(0.45), radius: 20, y: 8)

                        BroadcastPickerView()
                            .frame(width: 88, height: 88)
                    }

                    Text("上の丸ボタンをタップ →「ブロードキャストを開始」")
                        .font(.footnote.weight(.semibold))
                        .foregroundColor(.white.opacity(0.9))
                }

                Spacer()

                // Quick tips card
                VStack(alignment: .leading, spacing: 8) {
                    Label("画質・FPS設定（最大120fps）はPC側ウィンドウからいつでも切替できます", systemImage: "slider.horizontal.3")
                    Label("開始後はホームに戻ってゲームや他アプリをそのまま映せます", systemImage: "gamecontroller")
                    Label("止めるときは画面左上の赤い時間表示をタップして停止", systemImage: "stop.circle")
                }
                .font(.caption)
                .foregroundColor(.gray)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
                .background(Color.white.opacity(0.05))
                .cornerRadius(14)
                .padding(.horizontal, 20)
                .padding(.bottom, 20)
            }
        }
        .onAppear { pcBrowser.start() }
        .onDisappear { pcBrowser.stop() }
    }
}
