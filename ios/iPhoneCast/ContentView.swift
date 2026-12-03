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

struct CastTabView: View {
    @StateObject private var pcBrowser = PCBrowserModel()
    @ObservedObject var remote: PCRemoteClient

    private var isPCFound: Bool {
        !pcBrowser.discoveredHosts.isEmpty || remote.isConnected
    }

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Color(red: 0.06, green: 0.08, blue: 0.13), Color(red: 0.10, green: 0.13, blue: 0.21)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()

            VStack(spacing: 20) {
                VStack(spacing: 5) {
                    Text("自作アプリ")
                        .font(.system(size: 30, weight: .bold, design: .rounded))
                        .foregroundColor(.white)
                    Text("画面共有(最大120fps) / PC操作 / マクロ / 静音カメラ")
                        .font(.caption)
                        .foregroundColor(.gray)
                }
                .padding(.top, 18)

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
                    Button(action: {
                        pcBrowser.start()
                        remote.reconnect()
                    }) {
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
                VStack(spacing: 14) {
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
                            .frame(width: 132, height: 132)
                            .shadow(color: (isPCFound ? Color.blue : Color.black).opacity(0.45), radius: 20, y: 8)

                        BroadcastPickerView()
                            .frame(width: 86, height: 86)
                    }

                    Text("丸ボタンをタップ →「ブロードキャストを開始」")
                        .font(.footnote.weight(.semibold))
                        .foregroundColor(.white.opacity(0.9))
                }

                Spacer()

                VStack(alignment: .leading, spacing: 8) {
                    Label("画質・FPS設定（最大120fps）はPC側からいつでも切替できます", systemImage: "slider.horizontal.3")
                    Label("下のタブから PC画面操作・連打/スライドマクロ・静音カメラ が使えます", systemImage: "rectangle.grid.2x2")
                    Label("共有を止めるときは画面左上の赤い時間表示をタップ", systemImage: "stop.circle")
                }
                .font(.caption)
                .foregroundColor(.gray)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .background(Color.white.opacity(0.05))
                .cornerRadius(14)
                .padding(.horizontal, 20)
                .padding(.bottom, 16)
            }
        }
        .onAppear { pcBrowser.start() }
        .onDisappear { pcBrowser.stop() }
    }
}

struct ContentView: View {
    @StateObject private var remote = PCRemoteClient()
    @State private var selectedTab: Int = 0

    var body: some View {
        TabView(selection: $selectedTab) {
            CastTabView(remote: remote)
                .tabItem {
                    Image(systemName: "airplayvideo")
                    Text("画面共有")
                }
                .tag(0)

            PCControlTabView(remote: remote)
                .tabItem {
                    Image(systemName: "desktopcomputer")
                    Text("PC操作")
                }
                .tag(1)

            MacroTabView(remote: remote)
                .tabItem {
                    Image(systemName: "bolt.fill")
                    Text("マクロ")
                }
                .tag(2)

            CameraTabView(remote: remote)
                .tabItem {
                    Image(systemName: "camera.fill")
                    Text("カメラ")
                }
                .tag(3)
        }
        .accentColor(Color(red: 0.30, green: 0.65, blue: 1.0))
        .onAppear { remote.start() }
        .onDisappear { remote.stop() }
    }
}
