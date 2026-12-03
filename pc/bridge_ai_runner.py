"""
Direct iPhoneCast -> Bridge RL AI Integration Runner.

Feeds 60fps+ raw BGR frames straight from IPhoneCastReceiver's RAM into
bridge-rl-ai's OpenCV analyzer, BridgeTipTracker, FastBridgeBanditRL, and BLE Mouse:
  - Zero desktop screenshots (works even when the viewer window is minimized!)
  - Zero Discord 30fps cap / cloud latency
  - Auto-pause guard: immediately pauses if iPhone switches to another app / portrait / lock screen,
    and automatically re-homes cursor & resumes once the bridge game returns!
  - Manual Pause / Resume toggle without disconnecting Bluetooth.
  - Reuses existing trained model (bridge_bandit_iphone.npz), BLE positions, and play_log.csv.
"""

from __future__ import annotations

from dataclasses import dataclass
from pathlib import Path
import sys
import threading
import time
from typing import Any, Callable, Optional

import cv2
import numpy as np

BRIDGE_AI_DIR = Path(r"C:\Users\user\Desktop\bridge-rl-ai")
BRIDGE_AI_AVAILABLE = (BRIDGE_AI_DIR / "iphone_bridge.py").exists()

_MOD_LOCK = threading.Lock()
_IB_MOD = None
_BANDIT_CLS = None
_IMPORT_ERR = ""


def _ensure_loaded() -> bool:
    global _IB_MOD, _BANDIT_CLS, _IMPORT_ERR
    if _IB_MOD is not None and _BANDIT_CLS is not None:
        return True
    with _MOD_LOCK:
        if _IB_MOD is not None and _BANDIT_CLS is not None:
            return True
        try:
            if str(BRIDGE_AI_DIR) not in sys.path:
                sys.path.insert(0, str(BRIDGE_AI_DIR))
            import iphone_bridge as ib
            from fast_bandit_rl import FastBridgeBanditRL

            _IB_MOD = ib
            _BANDIT_CLS = FastBridgeBanditRL
            _IMPORT_ERR = ""
            return True
        except Exception as exc:
            _IMPORT_ERR = str(exc)
            return False


def is_bridge_game_screen(frame: Optional[np.ndarray], info: dict[str, Any], cfg: dict[str, Any]) -> tuple[bool, str]:
    """
    Strictly verify that `frame` is actually the Bridge mini-game (PLAYING, START!, or GAME_OVER)
    so switching to Home / LINE / Safari / YouTube / Lock Screen NEVER triggers accidental clicks.
    """
    if frame is None or frame.size == 0:
        return False, "画面共有なし"
    h, w = frame.shape[:2]
    if w < h:
        return False, "縦画面（ゲーム外）"
    if info.get("state") == "BLACK_SCREEN":
        return False, "暗転・スリープ画面"

    hsv = cv2.cvtColor(frame, cv2.COLOR_BGR2HSV)

    # Ocean blue strip (y: 0.72..0.95, x: 0.05..0.75)
    sea_roi = hsv[int(h * 0.72) : int(h * 0.95), int(w * 0.05) : int(w * 0.75)]
    sea_blue = float(
        ((sea_roi[:, :, 0] >= 85) & (sea_roi[:, :, 0] <= 125) & (sea_roi[:, :, 1] >= 45) & (sea_roi[:, :, 2] >= 40)).mean()
        * 100.0
    )

    # Sky cyan/blue region (y: 0.12..0.55, x: 0.15..0.85)
    sky_roi = hsv[int(h * 0.12) : int(h * 0.55), int(w * 0.15) : int(w * 0.85)]
    sky_blue = float(
        ((sky_roi[:, :, 0] >= 85) & (sky_roi[:, :, 0] <= 120) & (sky_roi[:, :, 1] >= 25)).mean()
        * 100.0
    )

    if info.get("is_gameover"):
        # Genuine GAME OVER screen has dimmed ocean/sky + bright blue "もう一度" button
        retry_roi = hsv[int(h * 0.70) : int(h * 0.86), int(w * 0.30) : int(w * 0.52)]
        retry_blue = float(
            ((retry_roi[:, :, 0] >= 90) & (retry_roi[:, :, 0] <= 120) & (retry_roi[:, :, 1] >= 80) & (retry_roi[:, :, 2] >= 100)).mean()
            * 100.0
        )
        if sea_blue >= 14.0 and sky_blue >= 18.0 and retry_blue >= 14.0:
            return True, "GAME_OVER"
        return False, "別画面を検知"

    # PLAYING / START! must show blue ocean + blue sky + brown wood pillars
    bot_roi = hsv[int(h * 0.86) : int(h * 0.97), : int(w * 0.76)]
    low = np.array(cfg["pillar_hsv_low"], dtype=np.uint8)
    high = np.array(cfg["pillar_hsv_high"], dtype=np.uint8)
    pillar_pct = float((cv2.inRange(bot_roi, low, high) > 0).mean() * 100.0)

    if sea_blue >= 30.0 and sky_blue >= 35.0 and pillar_pct >= 10.0:
        return True, str(info.get("state", "PLAYING"))
    return False, "別画面を検知"


@dataclass
class AIStats:
    running: bool = False
    paused: bool = False
    auto_paused: bool = False
    status_text: str = "待機中"
    last_outcome: str = ""
    streak: int = 0
    total_steps: int = 0
    total_successes: int = 0
    total_perfects: int = 0
    confidence_pct: float = 0.0
    tip_err_px: Optional[float] = None
    last_offset_ms: float = 0.0
    best_offset_ms: float = 0.0
    ble_subs: int = 0
    error_text: str = ""


class BridgeAIRunner:
    """Thread-safe controller that runs bridge-rl-ai directly on iPhoneCast frames."""

    def __init__(self, frame_provider: Callable[[], Optional[np.ndarray]]) -> None:
        self._frame_provider = frame_provider
        self._lock = threading.Lock()
        self._stop_event = threading.Event()
        self._manual_pause_event = threading.Event()
        self._auto_pause_enabled = True
        self._thread: Optional[threading.Thread] = None
        self._stats = AIStats()
        self._cfg_cache: Optional[dict] = None
        self._loading_overlay = False

    @property
    def is_running(self) -> bool:
        with self._lock:
            return self._stats.running

    @property
    def is_manual_paused(self) -> bool:
        return self._manual_pause_event.is_set()

    def set_auto_pause_enabled(self, enabled: bool) -> None:
        with self._lock:
            self._auto_pause_enabled = bool(enabled)

    def set_manual_pause(self, paused: bool) -> None:
        if paused:
            self._manual_pause_event.set()
            self._set_status(paused=True, status_text="⏸ 手動で一時停止中（「▶ 再開」で戻ります）")
        else:
            self._manual_pause_event.clear()
            self._set_status(paused=False, status_text="再開準備中...")

    def toggle_manual_pause(self) -> bool:
        next_state = not self._manual_pause_event.is_set()
        self.set_manual_pause(next_state)
        return next_state

    def get_stats(self) -> AIStats:
        with self._lock:
            s = self._stats
            return AIStats(
                running=s.running,
                paused=s.paused,
                auto_paused=s.auto_paused,
                status_text=s.status_text,
                last_outcome=s.last_outcome,
                streak=s.streak,
                total_steps=s.total_steps,
                total_successes=s.total_successes,
                total_perfects=s.total_perfects,
                confidence_pct=s.confidence_pct,
                tip_err_px=s.tip_err_px,
                last_offset_ms=s.last_offset_ms,
                best_offset_ms=s.best_offset_ms,
                ble_subs=s.ble_subs,
                error_text=s.error_text,
            )

    def render_overlay(self, frame_bgr: np.ndarray) -> np.ndarray:
        """Draw live OpenCV pillar/gap/TAP-ready detection overlay on the given BGR frame."""
        if not BRIDGE_AI_AVAILABLE or frame_bgr is None or frame_bgr.size == 0:
            return frame_bgr
        if _IB_MOD is None:
            if not self._loading_overlay:
                self._loading_overlay = True
                threading.Thread(target=_ensure_loaded, daemon=True).start()
            return frame_bgr
        try:
            if self._cfg_cache is None:
                self._cfg_cache = _IB_MOD.load_config()
            info = _IB_MOD.analyze_frame(frame_bgr, self._cfg_cache)
            is_game, reason = is_bridge_game_screen(frame_bgr, info, self._cfg_cache)
            vis = _IB_MOD.draw_debug_overlay(frame_bgr, info, self._cfg_cache)
            if not is_game:
                cv2.putText(
                    vis,
                    f"AUTO-PAUSE GUARD: {reason}",
                    (10, 58),
                    cv2.FONT_HERSHEY_SIMPLEX,
                    0.65,
                    (0, 165, 255),
                    2,
                    cv2.LINE_AA,
                )
            return vis
        except Exception:
            return frame_bgr

    def start(self) -> None:
        if not BRIDGE_AI_AVAILABLE:
            with self._lock:
                self._stats.error_text = f"bridge-rl-ai が見つかりません: {BRIDGE_AI_DIR}"
                self._stats.status_text = self._stats.error_text
            return

        with self._lock:
            if self._stats.running:
                return
            self._stop_event.clear()
            self._manual_pause_event.clear()
            self._stats = AIStats(running=True, status_text="AIモジュール＆Bluetooth起動中...")
            self._thread = threading.Thread(target=self._run_loop, daemon=True)
            self._thread.start()

    def stop(self) -> None:
        self._stop_event.set()
        self._manual_pause_event.clear()
        th = self._thread
        if th is not None and th.is_alive() and th is not threading.current_thread():
            th.join(timeout=3.0)
        with self._lock:
            self._stats.running = False
            self._stats.paused = False
            self._stats.auto_paused = False
            if not self._stats.error_text:
                self._stats.status_text = "停止しました（学習データ保存済み）"

    def _set_status(self, **kwargs) -> None:
        with self._lock:
            for k, v in kwargs.items():
                setattr(self._stats, k, v)

    def _run_loop(self) -> None:
        if not _ensure_loaded():
            self._set_status(
                running=False,
                error_text=f"読込エラー: {_IMPORT_ERR}",
                status_text=f"読込エラー: {_IMPORT_ERR}",
            )
            return

        ib = _IB_MOD
        FastBridgeBanditRL = _BANDIT_CLS
        assert ib is not None and FastBridgeBanditRL is not None
        env = None
        try:
            cfg = ib.load_config()
            self._cfg_cache = cfg
            ib.set_prevent_sleep(True)

            env = ib.IPhoneBridgeEnv(
                cfg,
                use_ble=True,
                frame_provider=self._frame_provider,
                stop_event=self._stop_event,
                poll_interval_sec=0.016,
            )

            ble_subs = env.ble_mouse.subscribers if env.ble_mouse is not None else 0
            self._set_status(ble_subs=ble_subs)

            if env.ble_mouse is not None and ble_subs == 0:
                self._set_status(status_text="Bluetooth接続待ち（iPhoneのBluetooth＆AssistiveTouchを確認）")
                while not self._stop_event.is_set() and env.ble_mouse.subscribers == 0:
                    time.sleep(0.3)
                if self._stop_event.is_set():
                    return
                ble_subs = env.ble_mouse.subscribers
                self._set_status(ble_subs=ble_subs)

            if ib.BANDIT_MODEL_PATH.exists():
                agent = FastBridgeBanditRL.load(ib.BANDIT_MODEL_PATH)
            else:
                agent = FastBridgeBanditRL()

            self._set_status(
                status_text="ゲーム画面を確認中...",
                total_steps=agent.total_steps,
                total_successes=agent.total_successes,
                total_perfects=agent.total_perfects,
                confidence_pct=agent.confidence_pct,
                best_offset_ms=agent.best_offset_ms,
            )

            needs_rehome = True
            was_paused = False
            game_confirm_streak = 0
            streak = 0

            obs, info = env._observe()

            while not self._stop_event.is_set():
                if env.ble_mouse is not None:
                    self._set_status(ble_subs=env.ble_mouse.subscribers)

                # 1. Manual pause check
                if self._manual_pause_event.is_set():
                    was_paused = True
                    needs_rehome = True
                    game_confirm_streak = 0
                    self._set_status(
                        paused=True,
                        auto_paused=False,
                        status_text="⏸ 手動で一時停止中（「▶ 再開」で戻ります）",
                    )
                    time.sleep(0.20)
                    continue

                # 2. Auto-pause guard when screen is NOT the bridge game
                raw_frame = self._frame_provider()
                obs, info = env._observe()
                with self._lock:
                    guard_on = self._auto_pause_enabled

                if guard_on:
                    is_game, reason = is_bridge_game_screen(raw_frame, info, cfg)
                    if not is_game:
                        was_paused = True
                        needs_rehome = True
                        game_confirm_streak = 0
                        self._set_status(
                            paused=False,
                            auto_paused=True,
                            status_text=f"⏸ 自動一時停止中（{reason} → ゲーム画面に戻ると自動再開）",
                        )
                        time.sleep(0.25)
                        continue

                    # Require 3 consecutive game frames before resuming after any pause
                    if was_paused:
                        game_confirm_streak += 1
                        if game_confirm_streak < 3:
                            self._set_status(
                                paused=False,
                                auto_paused=True,
                                status_text="ゲーム画面を検知！再開確認中...",
                            )
                            time.sleep(0.18)
                            continue
                        was_paused = False
                        self._set_status(paused=False, auto_paused=False)

                else:
                    if raw_frame is None or info.get("state") == "BLACK_SCREEN":
                        self._set_status(status_text="iPhoneの画面共有を待機中...")
                        time.sleep(0.25)
                        continue
                    self._set_status(paused=False, auto_paused=False)

                # 3. Re-home BLE cursor onto saved TAP button on initial start or after pause
                if needs_rehome:
                    if env.ble_mouse is not None and cfg.get("ble_tap_pos"):
                        self._set_status(status_text="BLEカーソルを「タップ」ボタンへ自動位置合わせ中...")
                        env.ble_mouse.goto_saved_pos(cfg["ble_tap_pos"])
                    needs_rehome = False

                # 4. Handle GAME OVER (only when verified to be the genuine game over screen!)
                if info.get("is_gameover"):
                    self._set_status(status_text="GAME OVER → 自動リトライ中...")
                    obs, info = env.reset()
                    continue

                if info.get("is_start_banner"):
                    self._set_status(status_text="START! 待機中...")
                    obs, info = env.reset()
                    continue

                gap_n = float(obs[0])
                width_n = float(obs[1])
                dy_n = float(info.get("dy_norm", 0.0))
                dy_px = int(info.get("dy_px", 0))
                if gap_n <= 0.005 or width_n <= 0.005 or not info.get("tap_btn_ready"):
                    self._set_status(status_text="次の柱＆タップ準備を待機中...")
                    time.sleep(0.08)
                    continue

                # 5. Execute bridge step!
                self._set_status(paused=False, auto_paused=False, status_text="稼働中（最小化しても裏で動作）")
                hold_sec = agent.select_action(gap_n, width_n, dy_n)
                next_obs, reward, terminated, truncated, step_info = env.step(
                    np.array([hold_sec], dtype=np.float32)
                )
                if self._stop_event.is_set():
                    break

                # If user switched away mid-step, don't corrupt learning with a fake MISS!
                if guard_on:
                    post_frame = self._frame_provider()
                    post_ok, _ = is_bridge_game_screen(post_frame, step_info, cfg)
                    if not post_ok:
                        was_paused = True
                        needs_rehome = True
                        game_confirm_streak = 0
                        self._set_status(
                            auto_paused=True,
                            status_text="⏸ 操作中に別画面へ切り替わったため自動一時停止（学習スキップ）",
                        )
                        continue

                outcome = str(step_info.get("outcome", "OK"))
                tip_err_px = step_info.get("tip_err_px")
                tip_err_norm = step_info.get("tip_err_norm")

                tip_rejection = agent.update(
                    gap_n,
                    width_n,
                    hold_sec,
                    outcome,
                    dy_norm=dy_n,
                    tip_err_norm=tip_err_norm,
                )
                if tip_rejection and hasattr(env, "last_bridge_tip"):
                    env.last_bridge_tip.save_snapshot(outcome, env.step_count, reason=tip_rejection)
                if outcome != "TIME_UP":
                    agent.save(ib.BANDIT_MODEL_PATH)
                    ib.append_play_log(gap_n, width_n, dy_n, dy_px, hold_sec, outcome, tip_err_px=tip_err_px)

                streak = (streak + 1) if outcome in ("PERFECT", "GREAT", "GOOD", "OK") else 0
                self._set_status(
                    last_outcome=outcome,
                    streak=streak,
                    total_steps=agent.total_steps,
                    total_successes=agent.total_successes,
                    total_perfects=agent.total_perfects,
                    confidence_pct=agent.confidence_pct,
                    tip_err_px=tip_err_px,
                    last_offset_ms=agent.last_offset_ms,
                    best_offset_ms=agent.best_offset_ms,
                )

                obs, info = next_obs, step_info

        except Exception as exc:
            self._set_status(error_text=str(exc), status_text=f"エラー: {exc}")
        finally:
            if env is not None:
                try:
                    env.close()
                except Exception:
                    pass
            try:
                ib.set_prevent_sleep(False)
            except Exception:
                pass
            with self._lock:
                self._stats.running = False
                self._stats.paused = False
                self._stats.auto_paused = False
