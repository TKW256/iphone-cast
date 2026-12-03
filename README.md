# iPhoneCast — 自分専用の完全無料 60fps 画面共有アプリ

Discord無料版の30fps制限やクラウド遅延をなくし、**同じWi-Fi内のWindows PCへ60fps・超低遅延でiPhone画面を直送**する自作iOSアプリ＆PCレシーバーです。

## 特徴
- **最大120fps / ハードウェアH.264（VideoToolbox）**：iPhoneのハードウェアエンコーダーを使い、メモリ消費を抑えながら超滑らかに送信（120fps時はアプリ側スロットル解除・上限なし動作。※OSのReplayKit側の上限はiPhone機種・iOSバージョンに依存します）
- **IPアドレス入力不要（Bonjour自動検出）**：PC側を起動するだけでiPhoneが自動でPCを発見（無料Apple IDでApp Groupが使えない制約を完全回避）
- **PC側から画質・FPSをリアルタイム変更**：`120fps 最大 (720p)` / `120fps 超低遅延 (540p)` / `90fps スムーズ (720p)` / `60fps 標準 (720p)` / `60fps 高画質 (1080p)` / `30fps 省電力` をワンクリック切替
- **Python AI直結対応**：`pc/receiver_core.py` の `IPhoneCastReceiver.get_latest_frame()` から、スクショなしで直接60fpsのOpenCVフレーム（NumPy BGR画像）を取得可能

---

## セットアップ手順（Mac不要・完全0円）

### ① GitHub Actions で `iPhoneCast.ipa` を自動ビルド（無料）
このフォルダをGitHubリポジトリにpushすると、GitHubのクラウドMac（`macos-15`）が自動でビルドし、**Actions → Build iPhoneCast IPA → Artifacts** から `iPhoneCast-ipa`（`iPhoneCast.ipa`）をダウンロードできます。

### ② Windows PC から iPhone へインストール（無料）
- **[Sideloadly](https://sideloadly.io/)**（一番簡単）または **[AltStore](https://altstore.io/)** をWindowsにインストール
- iPhoneをUSBケーブルでPCに接続し、ダウンロードした `iPhoneCast.ipa` をドラッグ＆ドロップして自分のApple ID（無料）で転送
- iPhoneの **設定 → 一般 → VPNとデバイス管理** で自分のApple IDを「信頼」
- iPhoneの **設定 → プライバシーとセキュリティ → デベロッパモード** をON（初回のみ）

> ※ 無料Apple IDの場合、7日ごとに再署名が必要です（AltStore / SideStore なら同じWi-Fiで自動更新できます）。

### ③ 使い方
1. Windows PCで `iPhone画面共有を起動.bat` をダブルクリック（初回のみWindowsファイアウォールの「プライベートネットワークを許可」を押してください）。
2. iPhoneで **iPhoneCast** アプリを開きます（初回の「ローカルネットワーク上のデバイスを検索」は **許可** にしてください）。
3. `Windows PC 接続準備OK` になったら、中央の丸ボタンをタップ → **「ブロードキャストを開始」**！
4. ホームに戻ってゲームや好きなアプリを開くと、PCウィンドウに60fpsでそのまま映ります。
