"""
iPhoneCast PC Remote Control, Screen-to-iPhone Streamer, and Macro Engine.

Advertises `_iphonecast-ctrl._tcp.local.` on port 55889 via Bonjour (Zeroconf)
so the iPhoneCast iOS app discovers and connects with zero manual IP entry.

Wire framing (same 5-byte header as receiver_core):
  [uint8 type][uint32 BE length][payload]
  PC -> iPhone:
    0x10: JPEG frame of PC primary screen
    0x11: UTF-8 JSON status & macro presets
  iPhone -> PC:
    0x20: UTF-8 JSON command
"""

from __future__ import annotations

import ctypes
from ctypes import wintypes
import json
from pathlib import Path
import socket
import struct
import sys
import threading
import time
from typing import Any, Callable, Optional

import cv2
import mss
import numpy as np
from PIL import ImageGrab
from zeroconf import ServiceInfo, Zeroconf

from receiver_core import get_local_ipv4_addresses

BRIDGE_AI_DIR = Path(r"C:\Users\user\Desktop\bridge-rl-ai")
if str(BRIDGE_AI_DIR) not in sys.path:
    sys.path.insert(0, str(BRIDGE_AI_DIR))

CTRL_SERVICE_TYPE = "_iphonecast-ctrl._tcp.local."
CTRL_DEFAULT_PORT = 55889

PKT_PC_FRAME = 0x10
PKT_PC_STATUS = 0x11
PKT_CMD = 0x20
PKT_PHOTO = 0x21

# Windows API constants
MOUSEEVENTF_LEFTDOWN = 0x0002
MOUSEEVENTF_LEFTUP = 0x0004
MOUSEEVENTF_RIGHTDOWN = 0x0008
MOUSEEVENTF_RIGHTUP = 0x0010
MOUSEEVENTF_MIDDLEDOWN = 0x0020
MOUSEEVENTF_MIDDLEUP = 0x0040
MOUSEEVENTF_WHEEL = 0x0800
KEYEVENTF_KEYUP = 0x0002

CF_UNICODETEXT = 13
GMEM_MOVEABLE = 0x0002

VK_MAP: dict[str, int] = {
    "backspace": 0x08,
    "tab": 0x09,
    "enter": 0x0D,
    "shift": 0x10,
    "ctrl": 0x11,
    "alt": 0x12,
    "esc": 0x1B,
    "space": 0x20,
    "pageup": 0x21,
    "pagedown": 0x22,
    "end": 0x23,
    "home": 0x24,
    "left": 0x25,
    "up": 0x26,
    "right": 0x27,
    "down": 0x28,
    "delete": 0x2E,
    "win": 0x5B,
    "vol_mute": 0xAD,
    "vol_down": 0xAE,
    "vol_up": 0xAF,
    "media_next": 0xB0,
    "media_prev": 0xB1,
    "play_pause": 0xB3,
}

DEFAULT_PRESETS: list[dict[str, Any]] = [
    {
        "id": "iphone-rapid-tap",
        "name": "📱 高速タップ連打",
        "target": "iphone",
        "type": "rapid",
        "mode": "cursor",
        "nx": 0.5,
        "ny": 0.5,
        "action": "left",
        "hold_ms": 30,
        "interval_ms": 50,
        "delay_sec": 3,
        "count": 0,
    },
    {
        "id": "iphone-swipe-up",
        "name": "📱 上スワイプ繰り返し",
        "target": "iphone",
        "type": "slide",
        "nx1": 0.5,
        "ny1": 0.72,
        "nx2": 0.5,
        "ny2": 0.28,
        "duration_ms": 260,
        "interval_ms": 2500,
        "round_trip": False,
        "delay_sec": 3,
        "count": 0,
    },
    {
        "id": "iphone-slide-roundtrip",
        "name": "📱 左右往復スライド",
        "target": "iphone",
        "type": "slide",
        "nx1": 0.25,
        "ny1": 0.50,
        "nx2": 0.75,
        "ny2": 0.50,
        "duration_ms": 300,
        "interval_ms": 200,
        "round_trip": True,
        "delay_sec": 3,
        "count": 0,
    },
    {
        "id": "iphone-auto-scroll",
        "name": "📱 自動スクロール (下)",
        "target": "iphone",
        "type": "scroll",
        "direction": "down",
        "amount": 3,
        "interval_ms": 450,
        "delay_sec": 3,
        "count": 0,
    },
]


class _POINT(ctypes.Structure):
    _fields_ = [("x", ctypes.c_long), ("y", ctypes.c_long)]


class WinInput:
    """Zero-dependency Windows input controller using user32 / kernel32."""

    def __init__(self) -> None:
        self._user32 = ctypes.windll.user32
        self._kernel32 = ctypes.windll.kernel32
        self._kernel32.GlobalAlloc.argtypes = [wintypes.UINT, ctypes.c_size_t]
        self._kernel32.GlobalAlloc.restype = wintypes.HGLOBAL
        self._kernel32.GlobalLock.argtypes = [wintypes.HGLOBAL]
        self._kernel32.GlobalLock.restype = wintypes.LPVOID
        self._kernel32.GlobalUnlock.argtypes = [wintypes.HGLOBAL]
        self._user32.SetClipboardData.argtypes = [wintypes.UINT, wintypes.HANDLE]
        self._user32.SetClipboardData.restype = wintypes.HANDLE

        try:
            ctypes.windll.shcore.SetProcessDpiAwareness(2)
        except Exception:
            try:
                self._user32.SetProcessDPIAware()
            except Exception:
                pass

        self._lock = threading.Lock()
        self.screen_w, self.screen_h = self._query_screen_size()

    def _query_screen_size(self) -> tuple[int, int]:
        try:
            with mss.MSS() as sct:
                mon = sct.monitors[1] if len(sct.monitors) > 1 else sct.monitors[0]
                return int(mon["width"]), int(mon["height"])
        except Exception:
            return int(self._user32.GetSystemMetrics(0)), int(self._user32.GetSystemMetrics(1))

    def _norm_to_px(self, nx: float, ny: float) -> tuple[int, int]:
        x = max(0, min(self.screen_w - 1, int(round(nx * (self.screen_w - 1)))))
        y = max(0, min(self.screen_h - 1, int(round(ny * (self.screen_h - 1)))))
        return x, y

    def get_cursor_norm(self) -> tuple[float, float]:
        pt = _POINT()
        self._user32.GetCursorPos(ctypes.byref(pt))
        nx = max(0.0, min(1.0, pt.x / max(1, self.screen_w - 1)))
        ny = max(0.0, min(1.0, pt.y / max(1, self.screen_h - 1)))
        return nx, ny

    def set_cursor_norm(self, nx: float, ny: float) -> None:
        x, y = self._norm_to_px(nx, ny)
        self._user32.SetCursorPos(x, y)

    def move_rel(self, dx: float, dy: float) -> None:
        pt = _POINT()
        self._user32.GetCursorPos(ctypes.byref(pt))
        nx = max(0, min(self.screen_w - 1, int(round(pt.x + dx))))
        ny = max(0, min(self.screen_h - 1, int(round(pt.y + dy))))
        self._user32.SetCursorPos(nx, ny)

    def mouse_down(self, button: str = "left", nx: Optional[float] = None, ny: Optional[float] = None) -> None:
        with self._lock:
            if nx is not None and ny is not None:
                self.set_cursor_norm(nx, ny)
            flag = MOUSEEVENTF_RIGHTDOWN if button == "right" else MOUSEEVENTF_LEFTDOWN
            self._user32.mouse_event(flag, 0, 0, 0, 0)

    def mouse_up(self, button: str = "left", nx: Optional[float] = None, ny: Optional[float] = None) -> None:
        with self._lock:
            if nx is not None and ny is not None:
                self.set_cursor_norm(nx, ny)
            flag = MOUSEEVENTF_RIGHTUP if button == "right" else MOUSEEVENTF_LEFTUP
            self._user32.mouse_event(flag, 0, 0, 0, 0)

    def click(self, button: str = "left", nx: Optional[float] = None, ny: Optional[float] = None, double: bool = False) -> None:
        times = 2 if double else 1
        for i in range(times):
            self.mouse_down(button=button, nx=nx, ny=ny)
            time.sleep(0.015)
            self.mouse_up(button=button)
            if i == 0 and double:
                time.sleep(0.04)

    def scroll(self, delta: int) -> None:
        with self._lock:
            self._user32.mouse_event(MOUSEEVENTF_WHEEL, 0, 0, int(delta * 120), 0)

    def smooth_slide(
        self,
        nx1: float,
        ny1: float,
        nx2: float,
        ny2: float,
        duration_ms: int = 280,
        stop_event: Optional[threading.Event] = None,
    ) -> None:
        steps = max(8, min(120, int(duration_ms / 12)))
        step_sleep = max(0.004, (duration_ms / 1000.0) / steps)
        self.mouse_down("left", nx=nx1, ny=ny1)
        try:
            for i in range(1, steps + 1):
                if stop_event is not None and stop_event.is_set():
                    break
                t = i / steps
                # Smoothstep easing
                e = t * t * (3.0 - 2.0 * t)
                self.set_cursor_norm(nx1 + (nx2 - nx1) * e, ny1 + (ny2 - ny1) * e)
                time.sleep(step_sleep)
        finally:
            self.mouse_up("left")

    def tap_vk(self, vk: int, modifiers: tuple[int, ...] = ()) -> None:
        with self._lock:
            for m in modifiers:
                self._user32.keybd_event(m, 0, 0, 0)
            self._user32.keybd_event(vk, 0, 0, 0)
            time.sleep(0.015)
            self._user32.keybd_event(vk, 0, KEYEVENTF_KEYUP, 0)
            for m in reversed(modifiers):
                self._user32.keybd_event(m, 0, KEYEVENTF_KEYUP, 0)

    def send_named_key(self, name: str) -> None:
        k = name.lower().strip()
        combos = {
            "copy": (ord("C"), (VK_MAP["ctrl"],)),
            "paste": (ord("V"), (VK_MAP["ctrl"],)),
            "undo": (ord("Z"), (VK_MAP["ctrl"],)),
            "select_all": (ord("A"), (VK_MAP["ctrl"],)),
            "close_tab": (ord("W"), (VK_MAP["ctrl"],)),
            "win_d": (ord("D"), (VK_MAP["win"],)),
            "alt_tab": (VK_MAP["tab"], (VK_MAP["alt"],)),
            "alt_f4": (0x73, (VK_MAP["alt"],)),
        }
        if k in combos:
            vk, mods = combos[k]
            self.tap_vk(vk, mods)
            return
        if k in VK_MAP:
            self.tap_vk(VK_MAP[k])
            return
        if len(k) == 1 and k.isalnum():
            self.tap_vk(ord(k.upper()))

    def type_unicode_text(self, text: str) -> None:
        """Paste UTF-16 text (Japanese/Emoji/English) verbatim into active PC window via Ctrl+V."""
        if not text:
            return
        encoded = (text + "\0").encode("utf-16-le")
        with self._lock:
            if not self._user32.OpenClipboard(None):
                return
            try:
                self._user32.EmptyClipboard()
                hmem = self._kernel32.GlobalAlloc(GMEM_MOVEABLE, len(encoded))
                if not hmem:
                    return
                ptr = self._kernel32.GlobalLock(hmem)
                if not ptr:
                    return
                try:
                    ctypes.memmove(ptr, encoded, len(encoded))
                finally:
                    self._kernel32.GlobalUnlock(hmem)
                self._user32.SetClipboardData(CF_UNICODETEXT, hmem)
            finally:
                self._user32.CloseClipboard()
        time.sleep(0.02)
        self.tap_vk(ord("V"), (VK_MAP["ctrl"],))


class MacroRunner:
    """Runs rapid-tap, long-press, swipe/slide, and scroll macros on iPhone (BLE) or Windows PC."""

    def __init__(
        self,
        win_input: WinInput,
        presets_path: Path,
        on_state_change: Optional[Callable[[], None]] = None,
        can_use_ble: Optional[Callable[[], bool]] = None,
    ) -> None:
        self.inp = win_input
        self.presets_path = presets_path
        self.on_state_change = on_state_change
        self.can_use_ble = can_use_ble

        self._lock = threading.Lock()
        self._stop_event = threading.Event()
        self._thread: Optional[threading.Thread] = None
        self.running = False
        self.active_name = ""
        self.cycle_count = 0
        self.last_error = ""
        self.presets: list[dict[str, Any]] = self._load_presets()

    def _load_presets(self) -> list[dict[str, Any]]:
        if self.presets_path.exists():
            try:
                data = json.loads(self.presets_path.read_text(encoding="utf-8"))
                if isinstance(data, list) and data:
                    return data
            except Exception:
                pass
        return [dict(p) for p in DEFAULT_PRESETS]

    def save_presets(self, presets: list[dict[str, Any]]) -> None:
        with self._lock:
            self.presets = presets
            try:
                self.presets_path.write_text(
                    json.dumps(presets, ensure_ascii=False, indent=2),
                    encoding="utf-8",
                )
            except Exception:
                pass
        if self.on_state_change:
            self.on_state_change()

    def start(self, config: dict[str, Any]) -> None:
        self.stop()
        with self._lock:
            self._stop_event.clear()
            self.running = True
            self.active_name = str(config.get("name") or config.get("type") or "マクロ")
            self.cycle_count = 0
            self._thread = threading.Thread(target=self._run_worker, args=(dict(config),), daemon=True)
            self._thread.start()
        if self.on_state_change:
            self.on_state_change()

    def stop(self) -> None:
        self._stop_event.set()
        th = self._thread
        if th is not None and th.is_alive() and th is not threading.current_thread():
            th.join(timeout=1.5)
        with self._lock:
            was_running = self.running
            self.running = False
            self.active_name = ""
        if was_running and self.on_state_change:
            self.on_state_change()

    def _sleep(self, ms: float) -> bool:
        """Sleep ms milliseconds, returning False immediately if stopped."""
        end = time.perf_counter() + max(0.0, ms / 1000.0)
        while not self._stop_event.is_set():
            rem = end - time.perf_counter()
            if rem <= 0:
                return True
            time.sleep(min(0.02, rem))
        return False

    def _check_corner_failsafe(self) -> bool:
        """Stop macro safely if user pushes mouse cursor into top-left corner (0..2, 0..2)."""
        nx, ny = self.inp.get_cursor_norm()
        return nx <= 0.002 and ny <= 0.002

    def _run_worker(self, cfg: dict[str, Any]) -> None:
        target = str(cfg.get("target", "iphone"))
        if target == "iphone":
            self._run_iphone_ble_worker(cfg)
            return
        self._run_pc_worker(cfg)

    def _run_iphone_ble_worker(self, cfg: dict[str, Any]) -> None:
        mtype = str(cfg.get("type", "rapid"))
        base_name = str(cfg.get("name") or "スマホマクロ")
        max_count = max(0, int(cfg.get("count", 0)))
        delay_sec = max(0, min(15, int(cfg.get("delay_sec", 3))))
        done = 0
        ble = None
        try:
            if self.can_use_ble is not None and not self.can_use_ble():
                self.last_error = "橋AIがBluetoothを使用中です。先に橋AIを停止してください。"
                self.active_name = self.last_error
                if self.on_state_change:
                    self.on_state_change()
                return

            self.last_error = ""
            from ble_mouse import BleMouse

            self.active_name = f"Bluetooth準備中 ({base_name})"
            if self.on_state_change:
                self.on_state_change()

            ble = BleMouse()
            ble.start(wait_for_iphone_sec=2.0)

            # Wait for paired iPhone BLE mouse subscription if not connected yet
            if ble.subscribers == 0:
                self.active_name = "Bluetooth接続待ち（AssistiveTouch確認）"
                if self.on_state_change:
                    self.on_state_change()
                wait_until = time.perf_counter() + 12.0
                while not self._stop_event.is_set() and ble.subscribers == 0 and time.perf_counter() < wait_until:
                    time.sleep(0.2)
                if self._stop_event.is_set():
                    return
                if ble.subscribers == 0:
                    self.last_error = "iPhoneとBluetooth接続できませんでした"
                    return

            # Countdown before starting so user can switch to target iPhone app/game!
            for rem in range(delay_sec, 0, -1):
                if self._stop_event.is_set():
                    return
                self.active_name = f"{rem}秒後に開始: {base_name}"
                if self.on_state_change:
                    self.on_state_change()
                if not self._sleep(1000):
                    return

            self.active_name = f"📱 {base_name}"
            if self.on_state_change:
                self.on_state_change()

            while not self._stop_event.is_set():
                if mtype == "rapid":
                    hold_ms = max(22, min(5000, int(cfg.get("hold_ms", 30))))
                    interval_ms = max(25, int(cfg.get("interval_ms", 50)))
                    ble.long_press(hold_ms / 1000.0)
                    done += 1
                    self.cycle_count = done
                    if max_count > 0 and done >= max_count:
                        break
                    if not self._sleep(interval_ms):
                        break

                elif mtype == "slide":
                    nx1 = float(cfg.get("nx1", 0.5))
                    ny1 = float(cfg.get("ny1", 0.72))
                    nx2 = float(cfg.get("nx2", 0.5))
                    ny2 = float(cfg.get("ny2", 0.28))
                    dur = max(100, int(cfg.get("duration_ms", 260)))
                    interval_ms = max(60, int(cfg.get("interval_ms", 1000)))
                    round_trip = bool(cfg.get("round_trip", False))

                    # Map normalized delta (-1..1) to BLE HID relative units (~360 units spans screen)
                    dx = int(round((nx2 - nx1) * 360.0))
                    dy = int(round((ny2 - ny1) * 360.0))

                    if round_trip:
                        ble.drag_relative(dx, dy, duration_ms=dur, stop_event=self._stop_event, return_to_start=False)
                        if self._stop_event.is_set():
                            break
                        if not self._sleep(80):
                            break
                        ble.drag_relative(-dx, -dy, duration_ms=dur, stop_event=self._stop_event, return_to_start=False)
                    else:
                        ble.drag_relative(dx, dy, duration_ms=dur, stop_event=self._stop_event, return_to_start=True)

                    done += 1
                    self.cycle_count = done
                    if max_count > 0 and done >= max_count:
                        break
                    if not self._sleep(interval_ms):
                        break

                elif mtype == "scroll":
                    direction = str(cfg.get("direction", "down"))
                    amount = max(1, min(20, int(cfg.get("amount", 3))))
                    interval_ms = max(40, int(cfg.get("interval_ms", 450)))
                    wheel = -amount if direction == "down" else amount
                    ble.scroll(wheel)
                    done += 1
                    self.cycle_count = done
                    if max_count > 0 and done >= max_count:
                        break
                    if not self._sleep(interval_ms):
                        break
                else:
                    break
        except Exception as exc:
            self.last_error = str(exc)
        finally:
            if ble is not None:
                try:
                    ble.stop()
                except Exception:
                    pass
            with self._lock:
                self.running = False
                self.active_name = ""
            if self.on_state_change:
                self.on_state_change()

    def _run_pc_worker(self, cfg: dict[str, Any]) -> None:
        mtype = str(cfg.get("type", "rapid"))
        max_count = max(0, int(cfg.get("count", 0)))
        done = 0
        try:
            while not self._stop_event.is_set():
                if self._check_corner_failsafe():
                    break

                if mtype == "rapid":
                    mode = str(cfg.get("mode", "cursor"))
                    action = str(cfg.get("action", "left"))
                    interval_ms = max(10, int(cfg.get("interval_ms", 50)))
                    if action in ("left", "right"):
                        if mode == "point":
                            self.inp.click(action, nx=float(cfg.get("nx", 0.5)), ny=float(cfg.get("ny", 0.5)))
                        else:
                            self.inp.click(action)
                    else:
                        self.inp.send_named_key(action)
                    done += 1
                    self.cycle_count = done
                    if max_count > 0 and done >= max_count:
                        break
                    if not self._sleep(interval_ms):
                        break

                elif mtype == "slide":
                    nx1 = float(cfg.get("nx1", 0.5))
                    ny1 = float(cfg.get("ny1", 0.7))
                    nx2 = float(cfg.get("nx2", 0.5))
                    ny2 = float(cfg.get("ny2", 0.3))
                    dur = max(40, int(cfg.get("duration_ms", 280)))
                    interval_ms = max(20, int(cfg.get("interval_ms", 500)))
                    round_trip = bool(cfg.get("round_trip", False))

                    self.inp.smooth_slide(nx1, ny1, nx2, ny2, duration_ms=dur, stop_event=self._stop_event)
                    if self._stop_event.is_set():
                        break
                    if round_trip:
                        if not self._sleep(80):
                            break
                        self.inp.smooth_slide(nx2, ny2, nx1, ny1, duration_ms=dur, stop_event=self._stop_event)
                    done += 1
                    self.cycle_count = done
                    if max_count > 0 and done >= max_count:
                        break
                    if not self._sleep(interval_ms):
                        break

                elif mtype == "scroll":
                    direction = str(cfg.get("direction", "down"))
                    amount = max(1, min(20, int(cfg.get("amount", 2))))
                    interval_ms = max(30, int(cfg.get("interval_ms", 400)))
                    delta = -amount if direction == "down" else amount
                    self.inp.scroll(delta)
                    done += 1
                    self.cycle_count = done
                    if max_count > 0 and done >= max_count:
                        break
                    if not self._sleep(interval_ms):
                        break

                elif mtype == "sequence":
                    steps = cfg.get("steps", [])
                    if not isinstance(steps, list) or not steps:
                        break
                    for st in steps:
                        if self._stop_event.is_set() or self._check_corner_failsafe():
                            self._stop_event.set()
                            break
                        op = str(st.get("op", "wait"))
                        if op == "click":
                            self.inp.click(
                                str(st.get("button", "left")),
                                nx=float(st["nx"]) if "nx" in st else None,
                                ny=float(st["ny"]) if "ny" in st else None,
                            )
                        elif op == "slide":
                            self.inp.smooth_slide(
                                float(st.get("nx1", 0.5)),
                                float(st.get("ny1", 0.7)),
                                float(st.get("nx2", 0.5)),
                                float(st.get("ny2", 0.3)),
                                duration_ms=int(st.get("duration_ms", 250)),
                                stop_event=self._stop_event,
                            )
                        elif op == "key":
                            self.inp.send_named_key(str(st.get("key", "space")))
                        elif op == "scroll":
                            self.inp.scroll(int(st.get("delta", -2)))
                        elif op == "wait":
                            if not self._sleep(float(st.get("ms", 300))):
                                break
                    done += 1
                    self.cycle_count = done
                    if max_count > 0 and done >= max_count:
                        break
                else:
                    break
        finally:
            with self._lock:
                self.running = False
                self.active_name = ""
            if self.on_state_change:
                self.on_state_change()


def _recv_exact(sock: socket.socket, n: int) -> Optional[bytes]:
    buf = bytearray()
    while len(buf) < n:
        try:
            chunk = sock.recv(n - len(buf))
        except socket.timeout:
            return None
        except OSError:
            return None
        if not chunk:
            return None
        buf.extend(chunk)
    return bytes(buf)


class PCRemoteServer:
    """TCP + Bonjour server allowing iPhoneCast to view & control this PC, run macros, and receive photos."""

    def __init__(
        self,
        port: int = CTRL_DEFAULT_PORT,
        presets_path: Optional[Path] = None,
        photos_dir: Optional[Path] = None,
        on_photo_received: Optional[Callable[[Path], None]] = None,
        capture_fn: Optional[Callable[[], Optional[np.ndarray]]] = None,
        can_use_ble: Optional[Callable[[], bool]] = None,
    ) -> None:
        self.port = port
        self.host_name = socket.gethostname()
        self.photos_dir = photos_dir or (Path(__file__).resolve().parent.parent / "photos")
        self.on_photo_received = on_photo_received
        self._capture_fn = capture_fn
        self.last_photo_name: str = ""
        self.inp = WinInput()
        self.macro = MacroRunner(
            self.inp,
            presets_path or (Path(__file__).resolve().parent.parent / "macros.json"),
            on_state_change=self._push_status_async,
            can_use_ble=can_use_ble,
        )

        self._stop_event = threading.Event()
        self._server_sock: Optional[socket.socket] = None
        self._client_sock: Optional[socket.socket] = None
        self._send_lock = threading.Lock()
        self._accept_thread: Optional[threading.Thread] = None
        self._stream_thread: Optional[threading.Thread] = None

        self._zc: Optional[Zeroconf] = None
        self._svc_info: Optional[ServiceInfo] = None

        # Stream settings controlled by iPhone
        self._stream_enabled = False
        self._stream_fps = 20
        self._stream_quality = 62
        self._stream_max_w = 960

        self.client_connected = False
        self.client_ip = ""

    def start(self) -> None:
        if self._accept_thread is not None and self._accept_thread.is_alive():
            return
        self._stop_event.clear()

        ips = get_local_ipv4_addresses()
        srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        srv.bind(("0.0.0.0", self.port))
        srv.listen(2)
        srv.settimeout(0.5)
        self._server_sock = srv

        try:
            self._zc = Zeroconf()
            safe_name = "".join(c if c.isalnum() or c in "-_" else "-" for c in self.host_name)[:40] or "WindowsPC"
            self._svc_info = ServiceInfo(
                type_=CTRL_SERVICE_TYPE,
                name=f"{safe_name}.{CTRL_SERVICE_TYPE}",
                addresses=[socket.inet_aton(ip) for ip in ips],
                port=self.port,
                properties={"host": safe_name, "ver": "2"},
                server=f"{safe_name}.local.",
            )
            self._zc.register_service(self._svc_info)
        except Exception as exc:
            print(f"[iPhoneCast-Ctrl] Bonjour登録警告: {exc}")

        self._accept_thread = threading.Thread(target=self._accept_loop, daemon=True)
        self._accept_thread.start()
        self._stream_thread = threading.Thread(target=self._stream_loop, daemon=True)
        self._stream_thread.start()

    def _send_packet(self, pkt_type: int, payload: bytes) -> bool:
        with self._send_lock:
            sock = self._client_sock
            if sock is None:
                return False
            try:
                sock.sendall(struct.pack("!BI", pkt_type, len(payload)) + payload)
                return True
            except OSError:
                return False

    def _build_status_payload(self, extra: Optional[dict[str, Any]] = None) -> bytes:
        nx, ny = self.inp.get_cursor_norm()
        data: dict[str, Any] = {
            "host": self.host_name,
            "screen_w": self.inp.screen_w,
            "screen_h": self.inp.screen_h,
            "macro_running": self.macro.running,
            "active_macro": self.macro.active_name,
            "macro_error": self.macro.last_error,
            "cycle_count": self.macro.cycle_count,
            "cursor_nx": round(nx, 4),
            "cursor_ny": round(ny, 4),
            "presets": self.macro.presets,
        }
        if extra:
            data.update(extra)
        return json.dumps(data, ensure_ascii=False).encode("utf-8")

    def _push_status_async(self) -> None:
        if self.client_connected:
            threading.Thread(
                target=lambda: self._send_packet(PKT_PC_STATUS, self._build_status_payload()),
                daemon=True,
            ).start()

    def _accept_loop(self) -> None:
        assert self._server_sock is not None
        while not self._stop_event.is_set():
            try:
                client, addr = self._server_sock.accept()
            except socket.timeout:
                continue
            except OSError:
                break

            client.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            client.settimeout(2.0)

            with self._send_lock:
                old = self._client_sock
                self._client_sock = client
            if old is not None:
                try:
                    old.close()
                except OSError:
                    pass

            self.client_connected = True
            self.client_ip = addr[0]
            self._stream_enabled = False
            self._send_packet(PKT_PC_STATUS, self._build_status_payload())

            try:
                self._read_commands(client)
            except Exception:
                pass
            finally:
                with self._send_lock:
                    if self._client_sock is client:
                        self._client_sock = None
                        self.client_connected = False
                        self._stream_enabled = False
                try:
                    client.close()
                except OSError:
                    pass

    def _read_commands(self, client: socket.socket) -> None:
        while not self._stop_event.is_set():
            try:
                hdr = _recv_exact(client, 5)
            except Exception:
                break
            if hdr is None:
                # Could be timeout; verify socket still alive via zero-cost check
                try:
                    if self._client_sock is not client:
                        break
                    # Keep waiting unless peer closed
                    client.settimeout(0.5)
                    peek = client.recv(1, socket.MSG_PEEK)
                    client.settimeout(2.0)
                    if peek == b"":
                        break
                    continue
                except socket.timeout:
                    client.settimeout(2.0)
                    continue
                except OSError:
                    break

            pkt_type, length = struct.unpack("!BI", hdr)
            if length > 25 * 1024 * 1024:
                break
            payload = _recv_exact(client, length) if length > 0 else b""
            if payload is None:
                break

            if pkt_type == PKT_CMD and payload:
                try:
                    cmd = json.loads(payload.decode("utf-8"))
                    self._handle_command(cmd)
                except Exception:
                    pass
            elif pkt_type == PKT_PHOTO and payload:
                self._save_received_photo(payload)

    def _save_received_photo(self, jpg_bytes: bytes) -> None:
        try:
            self.photos_dir.mkdir(parents=True, exist_ok=True)
            ts = time.strftime("%Y%m%d_%H%M%S")
            ms = int((time.time() % 1.0) * 1000)
            out = self.photos_dir / f"photo_{ts}_{ms:03d}.jpg"
            out.write_bytes(jpg_bytes)
            self.last_photo_name = out.name
            self._send_packet(
                PKT_PC_STATUS,
                self._build_status_payload({"photo_saved": out.name}),
            )
            if self.on_photo_received:
                self.on_photo_received(out)
        except Exception as exc:
            print(f"[iPhoneCast-Ctrl] 写真保存エラー: {exc}")

    def _handle_command(self, cmd: dict[str, Any]) -> None:
        action = str(cmd.get("cmd", ""))

        if action == "stream":
            self._stream_enabled = bool(cmd.get("enabled", True))
            self._stream_fps = max(5, min(30, int(cmd.get("fps", 20))))
            self._stream_quality = max(30, min(90, int(cmd.get("quality", 62))))
            self._stream_max_w = max(480, min(1920, int(cmd.get("max_w", 960))))
            return

        if action == "click":
            self.inp.click(
                button=str(cmd.get("button", "left")),
                nx=float(cmd["nx"]) if "nx" in cmd else None,
                ny=float(cmd["ny"]) if "ny" in cmd else None,
                double=bool(cmd.get("double", False)),
            )
        elif action == "mouse_down":
            self.inp.mouse_down(
                button=str(cmd.get("button", "left")),
                nx=float(cmd["nx"]) if "nx" in cmd else None,
                ny=float(cmd["ny"]) if "ny" in cmd else None,
            )
        elif action == "mouse_move":
            if "nx" in cmd and "ny" in cmd:
                self.inp.set_cursor_norm(float(cmd["nx"]), float(cmd["ny"]))
        elif action == "mouse_up":
            self.inp.mouse_up(
                button=str(cmd.get("button", "left")),
                nx=float(cmd["nx"]) if "nx" in cmd else None,
                ny=float(cmd["ny"]) if "ny" in cmd else None,
            )
        elif action == "move_rel":
            self.inp.move_rel(float(cmd.get("dx", 0)), float(cmd.get("dy", 0)))
        elif action == "scroll":
            self.inp.scroll(int(cmd.get("delta", -2)))
        elif action == "type_text":
            self.inp.type_unicode_text(str(cmd.get("text", "")))
        elif action == "key":
            self.inp.send_named_key(str(cmd.get("key", "")))
        elif action == "macro_start":
            cfg = cmd.get("config")
            if isinstance(cfg, dict):
                self.macro.start(cfg)
        elif action == "macro_stop":
            self.macro.stop()
        elif action == "macro_save_presets":
            presets = cmd.get("presets")
            if isinstance(presets, list):
                self.macro.save_presets(presets)
        elif action == "get_status" or action == "get_cursor":
            self._send_packet(PKT_PC_STATUS, self._build_status_payload())

    def _grab_screen_bgr(self, sct: mss.MSS) -> Optional[np.ndarray]:
        if self._capture_fn is not None:
            return self._capture_fn()
        try:
            mon = sct.monitors[1] if len(sct.monitors) > 1 else sct.monitors[0]
            raw = sct.grab(mon)
            return np.asarray(raw, dtype=np.uint8)[:, :, :3]
        except Exception:
            pass
        try:
            pil_img = ImageGrab.grab()
            return cv2.cvtColor(np.asarray(pil_img, dtype=np.uint8), cv2.COLOR_RGB2BGR)
        except Exception:
            return None

    def _stream_loop(self) -> None:
        sct = mss.MSS()
        try:
            while not self._stop_event.is_set():
                if not (self.client_connected and self._stream_enabled):
                    time.sleep(0.08)
                    continue

                t0 = time.perf_counter()
                try:
                    bgr = self._grab_screen_bgr(sct)
                    if bgr is None:
                        time.sleep(0.1)
                        continue
                    h, w = bgr.shape[:2]
                    if w > self._stream_max_w:
                        scale = self._stream_max_w / w
                        bgr = cv2.resize(bgr, (self._stream_max_w, max(1, int(h * scale))), interpolation=cv2.INTER_LINEAR)
                    ok, jpg = cv2.imencode(".jpg", bgr, [int(cv2.IMWRITE_JPEG_QUALITY), self._stream_quality])
                    if ok:
                        if not self._send_packet(PKT_PC_FRAME, jpg.tobytes()):
                            self._stream_enabled = False
                except Exception:
                    time.sleep(0.1)

                dt = time.perf_counter() - t0
                target = 1.0 / max(5, self._stream_fps)
                if dt < target:
                    time.sleep(target - dt)
        finally:
            sct.close()

    def stop(self) -> None:
        self._stop_event.set()
        self.macro.stop()
        with self._send_lock:
            if self._client_sock is not None:
                try:
                    self._client_sock.close()
                except OSError:
                    pass
                self._client_sock = None
        if self._server_sock is not None:
            try:
                self._server_sock.close()
            except OSError:
                pass
            self._server_sock = None
        if self._zc is not None:
            try:
                if self._svc_info is not None:
                    self._zc.unregister_service(self._svc_info)
                self._zc.close()
            except Exception:
                pass
            self._zc = None
