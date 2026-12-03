"""
iPhoneCast Windows PC All-in-One Companion Receiver GUI
- Receives up to 120fps H.264 screen mirroring from iPhone (`receiver_core.py`, port 55888).
- Hosts PC Remote Control (live PC screen to iPhone + touch/drag/keyboard),
  Macro Engine (rapid-click / slide / scroll / custom presets),
  and Instant Camera Photo Receiver (`remote_server.py`, port 55889).
"""

from __future__ import annotations

from datetime import datetime
import os
from pathlib import Path
import tkinter as tk
from tkinter import ttk

import cv2
from PIL import Image, ImageTk

from receiver_core import DEFAULT_PORT, IPhoneCastReceiver, StreamConfig, get_tailscale_ip
from remote_server import CTRL_DEFAULT_PORT, PCRemoteServer

BG = "#11131a"
CARD = "#1b1f2b"
CARD_ALT = "#252b3b"
FG = "#eef1f7"
MUTED = "#98a2b8"
ACCENT = "#4f8cff"
GREEN = "#39d98a"
AMBER = "#f5b74c"
RED = "#ff5c6c"

PRESETS: dict[str, StreamConfig] = {
    "120fps 最大 (720p)": StreamConfig(max_dim=1280, fps=120, bitrate=10_000_000),
    "120fps 超低遅延 (540p)": StreamConfig(max_dim=960, fps=120, bitrate=7_000_000),
    "90fps スムーズ (720p)": StreamConfig(max_dim=1280, fps=90, bitrate=8_000_000),
    "60fps 標準 (720p)": StreamConfig(max_dim=1280, fps=60, bitrate=6_000_000),
    "60fps 高画質 (1080p)": StreamConfig(max_dim=1920, fps=60, bitrate=10_000_000),
    "30fps 省電力 (720p)": StreamConfig(max_dim=1280, fps=30, bitrate=3_500_000),
}


class IPhoneCastViewer:
    def __init__(self, root: tk.Tk, *, auto_start: bool = True) -> None:
        self.root = root
        self.root.title("iPhoneCast — 画面共有 / PC遠隔操作 / マクロ / 写真受信")
        self.root.geometry("520x930")
        self.root.minsize(400, 560)
        self.root.configure(bg=BG)

        self.preset_var = tk.StringVar(value="120fps 最大 (720p)")
        self.topmost_var = tk.BooleanVar(value=False)
        self.extra_rot = 0  # 0, 90, 180, 270
        self.last_seq = -1
        self._photo: ImageTk.PhotoImage | None = None
        self._canvas_img_id: int | None = None

        self.base_dir = Path(__file__).resolve().parent.parent
        self.photos_dir = self.base_dir / "photos"
        self.receiver = IPhoneCastReceiver(port=DEFAULT_PORT, config=PRESETS[self.preset_var.get()])
        self.remote = PCRemoteServer(
            port=CTRL_DEFAULT_PORT,
            presets_path=self.base_dir / "macros.json",
            photos_dir=self.photos_dir,
            on_photo_received=self._on_photo_received,
        )
        self._build_ui()

        if auto_start:
            self.receiver.start()
            self.remote.start()
            self.root.protocol("WM_DELETE_WINDOW", self._on_close)
            self._tick_video()
            self._tick_status()

    def _build_ui(self) -> None:
        # ---- Top Control Bar ----
        top = tk.Frame(self.root, bg=CARD, padx=10, pady=8)
        top.pack(fill="x")

        row1 = tk.Frame(top, bg=CARD)
        row1.pack(fill="x")

        self.status_lbl = tk.Label(
            row1,
            text="🟡 iPhone 待機中（iPhoneCastを開くと自動接続します）",
            bg=CARD,
            fg=AMBER,
            font=("Yu Gothic UI", 9, "bold"),
            anchor="w",
        )
        self.status_lbl.pack(side="left", fill="x", expand=True)

        self.metrics_lbl = tk.Label(
            row1,
            text="-- fps",
            bg=CARD,
            fg=MUTED,
            font=("Consolas", 9, "bold"),
        )
        self.metrics_lbl.pack(side="right")

        row2 = tk.Frame(top, bg=CARD)
        row2.pack(fill="x", pady=(6, 0))

        style = ttk.Style()
        style.theme_use("clam")
        style.configure(
            "Dark.TCombobox",
            fieldbackground=CARD_ALT,
            background=CARD_ALT,
            foreground=FG,
            arrowcolor=FG,
            borderwidth=0,
        )

        self.preset_cb = ttk.Combobox(
            row2,
            textvariable=self.preset_var,
            values=list(PRESETS.keys()),
            state="readonly",
            width=20,
            style="Dark.TCombobox",
        )
        self.preset_cb.pack(side="left")
        self.preset_cb.bind("<<ComboboxSelected>>", self._on_preset_changed)

        tk.Button(
            row2,
            text="🔄 回転",
            command=self._rotate_90,
            bg=CARD_ALT,
            fg=FG,
            activebackground=ACCENT,
            activeforeground="#ffffff",
            relief="flat",
            padx=8,
            pady=3,
            font=("Yu Gothic UI", 9),
            cursor="hand2",
        ).pack(side="left", padx=(6, 0))

        tk.Button(
            row2,
            text="📸 スクショ",
            command=self._save_screenshot,
            bg=CARD_ALT,
            fg=FG,
            activebackground=ACCENT,
            activeforeground="#ffffff",
            relief="flat",
            padx=8,
            pady=3,
            font=("Yu Gothic UI", 9),
            cursor="hand2",
        ).pack(side="left", padx=(6, 0))

        tk.Checkbutton(
            row2,
            text="最前面",
            variable=self.topmost_var,
            command=self._toggle_topmost,
            bg=CARD,
            fg=FG,
            selectcolor=CARD_ALT,
            activebackground=CARD,
            activeforeground=FG,
            font=("Yu Gothic UI", 9),
        ).pack(side="right")

        # ---- Video Canvas ----
        self.canvas = tk.Canvas(self.root, bg="#080a0f", highlightthickness=0)
        self.canvas.pack(fill="both", expand=True)

        self.placeholder_id = self.canvas.create_text(
            260,
            390,
            text="iPhoneCast レシーバー＆PCリモコン 起動中\n\n"
                 "📺 画面共有：iPhone画面を最大120fpsでここに表示\n"
                 "🖥 PC操作：iPhoneからこのPC画面を見てタッチ操作\n"
                 "⚡ マクロ：連打・スライド・スクロールをiPhoneから制御\n"
                 "📸 カメラ：撮った写真を自動で photos フォルダへ保存",
            fill=MUTED,
            font=("Yu Gothic UI", 10),
            justify="center",
        )
        self.canvas.bind("<Configure>", self._on_canvas_resize)

        # ---- Bottom Remote / Macro / Photo / Tailscale Status Bar ----
        bottom = tk.Frame(self.root, bg=CARD, padx=10, pady=8)
        bottom.pack(fill="x")

        b_row1 = tk.Frame(bottom, bg=CARD)
        b_row1.pack(fill="x")

        self.remote_lbl = tk.Label(
            b_row1,
            text="📱 リモコン/カメラ: 待機中 (ポート 55889)",
            bg=CARD,
            fg=MUTED,
            font=("Yu Gothic UI", 9),
            anchor="w",
        )
        self.remote_lbl.pack(side="left", fill="x", expand=True)

        self.macro_stop_btn = tk.Button(
            b_row1,
            text="⏹ マクロ緊急停止",
            command=self._stop_macro,
            bg=RED,
            fg="#ffffff",
            activebackground="#ff3b4f",
            activeforeground="#ffffff",
            relief="flat",
            padx=10,
            pady=3,
            font=("Yu Gothic UI", 9, "bold"),
            cursor="hand2",
        )

        tk.Button(
            b_row1,
            text="📂 写真フォルダ",
            command=self._open_photos_folder,
            bg=CARD_ALT,
            fg=FG,
            activebackground=ACCENT,
            activeforeground="#ffffff",
            relief="flat",
            padx=8,
            pady=3,
            font=("Yu Gothic UI", 9),
            cursor="hand2",
        ).pack(side="right")

        b_row2 = tk.Frame(bottom, bg=CARD)
        b_row2.pack(fill="x", pady=(4, 0))

        self.tailscale_ip: str | None = get_tailscale_ip()
        self.tailscale_lbl = tk.Label(
            b_row2,
            text=f"🌐 Tailscale IP: {self.tailscale_ip}" if self.tailscale_ip else "🌐 Tailscale: 未接続（外出先から繋ぐときはTailscaleを起動）",
            bg=CARD,
            fg=ACCENT if self.tailscale_ip else MUTED,
            font=("Consolas", 8),
            anchor="w",
        )
        self.tailscale_lbl.pack(side="left", fill="x", expand=True)

        self.copy_ts_btn = tk.Button(
            b_row2,
            text="📋 IPコピー",
            command=self._copy_tailscale_ip,
            bg=CARD_ALT,
            fg=FG,
            activebackground=ACCENT,
            activeforeground="#ffffff",
            relief="flat",
            padx=6,
            pady=1,
            font=("Yu Gothic UI", 8),
            cursor="hand2",
        )
        if self.tailscale_ip:
            self.copy_ts_btn.pack(side="right")

    def _on_canvas_resize(self, event) -> None:
        if self.placeholder_id is not None:
            self.canvas.coords(self.placeholder_id, event.width // 2, event.height // 2)

    def _on_preset_changed(self, _event=None) -> None:
        cfg = PRESETS[self.preset_var.get()]
        self.receiver.update_config(cfg)

    def _rotate_90(self) -> None:
        self.extra_rot = (self.extra_rot + 90) % 360
        self.last_seq = -1

    def _toggle_topmost(self) -> None:
        self.root.attributes("-topmost", bool(self.topmost_var.get()))

    def _stop_macro(self) -> None:
        self.remote.macro.stop()

    def _copy_tailscale_ip(self) -> None:
        if not self.tailscale_ip:
            return
        self.root.clipboard_clear()
        self.root.clipboard_append(self.tailscale_ip)
        self.tailscale_lbl.configure(text=f"🌐 Tailscale IP: {self.tailscale_ip}（コピーしました！）", fg=GREEN)

    def _open_photos_folder(self) -> None:
        self.photos_dir.mkdir(parents=True, exist_ok=True)
        try:
            os.startfile(str(self.photos_dir))
        except Exception:
            pass

    def _on_photo_received(self, path: Path) -> None:
        self.root.after(
            0,
            lambda p=path: self.remote_lbl.configure(
                text=f"📸 写真を受信保存しました: {p.name}",
                fg=GREEN,
            ),
        )

    def _save_screenshot(self) -> None:
        frame, _ = self.receiver.get_latest_frame()
        if frame is None:
            return
        shots_dir = self.base_dir / "screenshots"
        shots_dir.mkdir(exist_ok=True)
        out = shots_dir / f"iphone_{datetime.now().strftime('%Y%m%d_%H%M%S')}.png"
        cv2.imwrite(str(out), frame)
        self.metrics_lbl.configure(text=f"保存: {out.name}", fg=GREEN)

    def _tick_video(self) -> None:
        frame, seq = self.receiver.get_latest_frame()
        if frame is not None and seq != self.last_seq:
            self.last_seq = seq
            img_bgr = frame
            if self.extra_rot == 90:
                img_bgr = cv2.rotate(img_bgr, cv2.ROTATE_90_CLOCKWISE)
            elif self.extra_rot == 180:
                img_bgr = cv2.rotate(img_bgr, cv2.ROTATE_180)
            elif self.extra_rot == 270:
                img_bgr = cv2.rotate(img_bgr, cv2.ROTATE_90_COUNTERCLOCKWISE)

            cw = max(1, self.canvas.winfo_width())
            ch = max(1, self.canvas.winfo_height())
            fh, fw = img_bgr.shape[:2]
            scale = min(cw / fw, ch / fh)
            nw = max(1, int(fw * scale))
            nh = max(1, int(fh * scale))

            resized = cv2.resize(img_bgr, (nw, nh), interpolation=cv2.INTER_LINEAR)
            rgb = cv2.cvtColor(resized, cv2.COLOR_BGR2RGB)
            self._photo = ImageTk.PhotoImage(image=Image.fromarray(rgb))

            if self.placeholder_id is not None:
                self.canvas.delete(self.placeholder_id)
                self.placeholder_id = None

            if self._canvas_img_id is None:
                self._canvas_img_id = self.canvas.create_image(cw // 2, ch // 2, image=self._photo, anchor="center")
            else:
                self.canvas.coords(self._canvas_img_id, cw // 2, ch // 2)
                self.canvas.itemconfigure(self._canvas_img_id, image=self._photo)

        self.root.after(4, self._tick_video)

    def _tick_status(self) -> None:
        st = self.receiver.get_stats()
        if st.connected:
            self.status_lbl.configure(
                text=f"🟢 画面共有中 ({st.client_ip})  {st.width}x{st.height}",
                fg=GREEN,
            )
            self.metrics_lbl.configure(
                text=f"{st.fps:4.1f} fps | {st.mbps:4.1f} Mbps",
                fg=GREEN if st.fps >= 45 else AMBER,
            )
        else:
            self.status_lbl.configure(
                text=f"🟡 画面共有待機中 ({st.local_ip}:{st.port})",
                fg=AMBER,
            )
            self.metrics_lbl.configure(text="-- fps", fg=MUTED)

        if self.remote.macro.running:
            self.remote_lbl.configure(
                text=f"⚡ マクロ実行中: {self.remote.macro.active_name} ({self.remote.macro.cycle_count}回)",
                fg=AMBER,
            )
            if not self.macro_stop_btn.winfo_ismapped():
                self.macro_stop_btn.pack(side="right", padx=(0, 6))
        else:
            if self.macro_stop_btn.winfo_ismapped():
                self.macro_stop_btn.pack_forget()
            if self.remote.client_connected:
                extra = f" | 最新写真: {self.remote.last_photo_name}" if self.remote.last_photo_name else ""
                self.remote_lbl.configure(
                    text=f"🟢 iPhone接続中 ({self.remote.client_ip}){extra}",
                    fg=GREEN,
                )
            else:
                self.remote_lbl.configure(
                    text=f"📱 リモコン/カメラ: 待機中 (ポート {self.remote.port})",
                    fg=MUTED,
                )

        ts_ip = get_tailscale_ip()
        if ts_ip != self.tailscale_ip:
            self.tailscale_ip = ts_ip
            if ts_ip:
                self.tailscale_lbl.configure(text=f"🌐 Tailscale IP: {ts_ip}", fg=ACCENT)
                if not self.copy_ts_btn.winfo_ismapped():
                    self.copy_ts_btn.pack(side="right")
            else:
                self.tailscale_lbl.configure(text="🌐 Tailscale: 未接続（外出先から繋ぐときはTailscaleを起動）", fg=MUTED)
                if self.copy_ts_btn.winfo_ismapped():
                    self.copy_ts_btn.pack_forget()

        self.root.after(400, self._tick_status)

    def _on_close(self) -> None:
        self.remote.stop()
        self.receiver.stop()
        self.root.destroy()


def main() -> None:
    root = tk.Tk()
    IPhoneCastViewer(root)
    root.mainloop()


if __name__ == "__main__":
    main()
