"""
iPhoneCast Windows PC Receiver Core
- Advertises `_iphonecast._tcp.local.` via Zeroconf (Bonjour) so iPhone auto-discovers this PC
  with zero manual IP entry and zero App Group entitlements.
- Accepts TCP H.264 Annex-B stream from iPhone ReplayKit Broadcast Upload Extension.
- Decodes frames with PyAV (FFmpeg) in zero-latency low_delay / SLICE mode at 60fps.
"""

from __future__ import annotations

from dataclasses import dataclass
import json
import socket
import struct
import threading
import time
from typing import Optional

import av
import cv2
import ifaddr
import numpy as np
from zeroconf import ServiceInfo, Zeroconf

SERVICE_TYPE = "_iphonecast._tcp.local."
DEFAULT_PORT = 55888

PKT_H264 = 0x01
PKT_META = 0x02
PKT_HEARTBEAT = 0x03


@dataclass
class StreamConfig:
    max_dim: int = 1280      # Max long-edge pixels (e.g., 1280 ~= 720p, 1920 ~= 1080p)
    fps: int = 60
    bitrate: int = 6_000_000  # bits/sec

    def to_json_line(self) -> bytes:
        return (json.dumps({
            "max_dim": self.max_dim,
            "fps": self.fps,
            "bitrate": self.bitrate,
        }) + "\n").encode("utf-8")


@dataclass
class ReceiverStats:
    connected: bool = False
    client_ip: str = ""
    fps: float = 0.0
    mbps: float = 0.0
    width: int = 0
    height: int = 0
    frame_count: int = 0
    orientation: int = 1
    local_ip: str = ""
    port: int = DEFAULT_PORT
    host_name: str = ""


def get_local_ipv4_addresses() -> list[str]:
    """Return active LAN IPv4 addresses (primary route first)."""
    ips: list[str] = []
    # Primary outbound interface IP
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.connect(("8.8.8.8", 80))
        primary = s.getsockname()[0]
        s.close()
        if primary and not primary.startswith("127."):
            ips.append(primary)
    except Exception:
        pass

    # Additional interface IPs via hostname resolution
    try:
        for info in socket.getaddrinfo(socket.gethostname(), None, socket.AF_INET):
            ip = info[4][0]
            if ip and not ip.startswith("127.") and not ip.startswith("169.254.") and ip not in ips:
                ips.append(ip)
    except Exception:
        pass

    return ips or ["127.0.0.1"]


def get_tailscale_ip() -> Optional[str]:
    """Return this PC's Tailscale IPv4 (100.64.0.0/10 CGNAT range) if Tailscale is active."""
    try:
        for adapter in ifaddr.get_adapters():
            for ip in adapter.ips:
                if isinstance(ip.ip, str):
                    parts = ip.ip.split(".")
                    if len(parts) == 4:
                        try:
                            a, b = int(parts[0]), int(parts[1])
                            if a == 100 and 64 <= b <= 127:
                                return ip.ip
                        except ValueError:
                            pass
    except Exception:
        pass
    return None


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


def _apply_exif_orientation(bgr: np.ndarray, orientation: int) -> np.ndarray:
    """Apply CGImagePropertyOrientation sent from iOS ReplayKit."""
    if orientation == 6:  # Right (90 deg CW)
        return cv2.rotate(bgr, cv2.ROTATE_90_CLOCKWISE)
    if orientation == 8:  # Left (90 deg CCW)
        return cv2.rotate(bgr, cv2.ROTATE_90_COUNTERCLOCKWISE)
    if orientation == 3:  # Down (180 deg)
        return cv2.rotate(bgr, cv2.ROTATE_180)
    return bgr


class IPhoneCastReceiver:
    """Thread-safe 60fps H.264 screen mirror receiver with Bonjour auto-discovery."""

    def __init__(self, port: int = DEFAULT_PORT, config: Optional[StreamConfig] = None) -> None:
        self.port = port
        self.config = config or StreamConfig()
        self.host_name = socket.gethostname()

        self._stop_event = threading.Event()
        self._server_sock: Optional[socket.socket] = None
        self._client_sock: Optional[socket.socket] = None
        self._client_lock = threading.Lock()
        self._thread: Optional[threading.Thread] = None

        self._zc: Optional[Zeroconf] = None
        self._svc_info: Optional[ServiceInfo] = None

        self._frame_lock = threading.Lock()
        self._latest_frame: Optional[np.ndarray] = None
        self._latest_seq: int = 0
        self._stats = ReceiverStats(port=port, host_name=self.host_name)

        # Rolling throughput metrics
        self._win_t = time.perf_counter()
        self._win_frames = 0
        self._win_bytes = 0

    def start(self) -> None:
        if self._thread is not None and self._thread.is_alive():
            return
        self._stop_event.clear()

        ips = get_local_ipv4_addresses()
        self._stats.local_ip = ips[0]

        # Open TCP listening socket
        srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        srv.bind(("0.0.0.0", self.port))
        srv.listen(2)
        srv.settimeout(0.5)
        self._server_sock = srv

        # Advertise Bonjour/mDNS service `_iphonecast._tcp.local.`
        try:
            self._zc = Zeroconf()
            safe_name = "".join(c if c.isalnum() or c in "-_" else "-" for c in self.host_name)[:40] or "WindowsPC"
            self._svc_info = ServiceInfo(
                type_=SERVICE_TYPE,
                name=f"{safe_name}.{SERVICE_TYPE}",
                addresses=[socket.inet_aton(ip) for ip in ips],
                port=self.port,
                properties={"host": safe_name, "ver": "1"},
                server=f"{safe_name}.local.",
            )
            self._zc.register_service(self._svc_info)
        except Exception as exc:
            # Server still works via direct IP even if mDNS fails
            print(f"[iPhoneCast] Bonjour登録警告: {exc}")

        self._thread = threading.Thread(target=self._accept_loop, daemon=True)
        self._thread.start()

    def update_config(self, config: StreamConfig) -> None:
        self.config = config
        with self._client_lock:
            sock = self._client_sock
            if sock is not None:
                try:
                    sock.sendall(self.config.to_json_line())
                except OSError:
                    pass

    def get_latest_frame(self) -> tuple[Optional[np.ndarray], int]:
        """Return (latest_bgr_frame, sequence_number)."""
        with self._frame_lock:
            return self._latest_frame, self._latest_seq

    def get_stats(self) -> ReceiverStats:
        with self._frame_lock:
            return ReceiverStats(
                connected=self._stats.connected,
                client_ip=self._stats.client_ip,
                fps=self._stats.fps,
                mbps=self._stats.mbps,
                width=self._stats.width,
                height=self._stats.height,
                frame_count=self._stats.frame_count,
                orientation=self._stats.orientation,
                local_ip=self._stats.local_ip,
                port=self._stats.port,
                host_name=self._stats.host_name,
            )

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
            client.settimeout(5.0)
            with self._client_lock:
                self._client_sock = client

            with self._frame_lock:
                self._stats.connected = True
                self._stats.client_ip = addr[0]
                self._stats.orientation = 1

            try:
                client.sendall(self.config.to_json_line())
                self._handle_client(client)
            except Exception:
                pass
            finally:
                with self._client_lock:
                    if self._client_sock is client:
                        self._client_sock = None
                try:
                    client.close()
                except OSError:
                    pass
                with self._frame_lock:
                    self._stats.connected = False
                    self._stats.fps = 0.0
                    self._stats.mbps = 0.0

    def _handle_client(self, client: socket.socket) -> None:
        codec = av.CodecContext.create("h264", "r")
        codec.thread_type = "SLICE"
        try:
            codec.flags |= av.codec.context.Flags.low_delay
        except Exception:
            pass

        self._win_t = time.perf_counter()
        self._win_frames = 0
        self._win_bytes = 0
        orientation = 1

        while not self._stop_event.is_set():
            hdr = _recv_exact(client, 5)
            if hdr is None:
                break
            pkt_type, length = struct.unpack("!BI", hdr)
            if length > 8 * 1024 * 1024:  # Sanity guard (8MB max single AU)
                break
            payload = _recv_exact(client, length) if length > 0 else b""
            if payload is None:
                break

            self._win_bytes += 5 + length

            if pkt_type == PKT_META:
                try:
                    meta = json.loads(payload.decode("utf-8"))
                    if "orientation" in meta:
                        orientation = int(meta["orientation"])
                        with self._frame_lock:
                            self._stats.orientation = orientation
                except Exception:
                    pass
                continue

            if pkt_type == PKT_HEARTBEAT:
                continue

            if pkt_type == PKT_H264 and payload:
                try:
                    frames = codec.decode(av.Packet(payload))
                except av.FFmpegError:
                    # Wait gracefully for next IDR keyframe
                    continue

                for frame in frames:
                    bgr = frame.to_ndarray(format="bgr24")
                    if orientation != 1:
                        bgr = _apply_exif_orientation(bgr, orientation)

                    self._win_frames += 1
                    now = time.perf_counter()
                    dt = now - self._win_t

                    with self._frame_lock:
                        self._latest_frame = bgr
                        self._latest_seq += 1
                        self._stats.frame_count += 1
                        self._stats.height, self._stats.width = bgr.shape[:2]
                        if dt >= 0.5:
                            self._stats.fps = self._win_frames / dt
                            self._stats.mbps = (self._win_bytes * 8.0) / (dt * 1_000_000.0)
                            self._win_t = now
                            self._win_frames = 0
                            self._win_bytes = 0

    def stop(self) -> None:
        self._stop_event.set()
        with self._client_lock:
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
        if self._thread is not None:
            self._thread.join(timeout=2.0)
