"""ARTY A7 | Live FFT Dashboard (FFT1 / IQ16 / 1024-point / UDP 8080).

Standalone modern Tkinter + Matplotlib viewer. It does NOT modify FPGA firmware.
Existing receive_fft.py remains untouched. Requires numpy, matplotlib and Tkinter.

Wire protocol: 20-byte little-endian <IIHHII header (FFT1 magic, frame_id,
chunk_idx, chunk_count, total_bytes, offset), followed by raw IQ16 payload.
One frame: 1024 complex IQ16 words = 4096 bytes, normally four chunks.
xfft_0 produces bit-reversed-order output; rearranged before plotting.
"""
from __future__ import annotations

import csv
import os
from collections import deque
from datetime import datetime
import queue
import socket
import struct
import threading
import time
import zlib
from pathlib import Path

import numpy as np
import tkinter as tk
from tkinter import filedialog, messagebox
from matplotlib.backends.backend_tkagg import FigureCanvasTkAgg
from matplotlib.figure import Figure
from matplotlib.ticker import MaxNLocator

# ---- FPGA protocol (matches existing receive_fft.py) -----------------------
UDP_HOST = "0.0.0.0"
UDP_PORT = 8080
N = 1024
WORD_BYTES = 4
FRAME_BYTES = N * WORD_BYTES
CHUNK_BYTES = 1024
HEADER = struct.Struct("<IIHHII")
MAGIC = 0x31544646  # bytes: FFT1
FRAME_TIMEOUT_S = 3.0
MAX_PENDING = 64
GUI_REFRESH_MS = 160
TARGET_FRAMES = 2000  # Stop automatically after 2000 complete FFT frames
AUTO_EXIT_ON_COMPLETE = os.environ.get("AUTO_EXIT_ON_COMPLETE") == "1"  # Keep GUI open for user unless automated
WAIT_FOR_FRESH_VITIS_RUN = True
NEW_RUN_MAX_FRAME_ID = 16
PLOT_PERIOD_S = 0.18
RATE_WINDOW_S = 5.0
SCRIPT_DIR = Path(__file__).resolve().parent

# Bit reversal is its own inverse, so natural[k] = raw[bit_reverse(k)].
REVERSE = np.asarray([int(f"{i:010b}"[::-1], 2) for i in range(N)], dtype=np.int32)

# ---- Visual identity ------------------------------------------------------
BG = "#080F1D"
PANEL = "#101C30"
CHART = "#121F34"
STROKE = "#233550"
TEXT = "#E9F1FF"
MUTED = "#8195B3"
BLUE = "#58A6FF"
TEAL = "#2DD4BF"
VIOLET = "#B49AFF"
CORAL = "#FF748D"
AMBER = "#FBBF5B"
SUCCESS = "#40DDA4"


def parse_fft(raw: bytes) -> dict:
    """Decode all 1024 IQ16 coefficients and calculate actual FFT/IFFT."""
    if len(raw) != FRAME_BYTES:
        raise ValueError(f"Expected {FRAME_BYTES} bytes, got {len(raw)}")
    words = np.frombuffer(raw, dtype="<u4")
    re = (words & 0xFFFF).astype(np.uint16).view(np.int16).astype(np.float64)
    im = ((words >> 16) & 0xFFFF).astype(np.uint16).view(np.int16).astype(np.float64)
    spectrum = (re + 1j * im)[REVERSE]
    mag = np.abs(spectrum)
    peak = float(max(mag.max(), 1e-12))
    db = np.full(N, -90.0, dtype=np.float64)
    good = mag > 0
    db[good] = 20 * np.log10(mag[good] / peak)
    wave = np.fft.ifft(spectrum).real
    return {
        "magnitude": mag,
        "db": db,
        "wave": wave,
        "bin128": float(mag[128]),
        "bin896": float(mag[896]),
        "peak_bin": int(mag.argmax()),
        "nonzero": int(np.count_nonzero(mag)),
        "spectrum": spectrum,
    }


class FFTReceiver(threading.Thread):
    """Receives / reconstructs UDP frames without blocking the Tk event loop."""

    def __init__(self, host: str = UDP_HOST, port: int = UDP_PORT):
        super().__init__(daemon=True, name="ArtyFFTReceiver")
        self.host = host
        self.port = port
        self.socket = None
        self.stop_flag = threading.Event()
        self.frames_for_plot = queue.Queue(maxsize=4)
        self.notifications = queue.Queue(maxsize=30)
        self.lock = threading.Lock()
        self.pending = {}
        self.session_dir = None
        self.udp_packets = 0
        self.valid_packets = 0
        self.invalid_packets = 0
        self.duplicate_chunks = 0
        self.expired_frames = 0
        self.completed_frames = 0
        self.display_overwrites = 0
        self.last_frame_id = None
        self.source = "—"
        self.last_packet_time = None
        self.last_frame_time = None
        self.frame_times = deque()
        self.payload_history = deque()  # (monotonic, payload bytes)
        self.started_at = None
        # Use high-resolution monotonic clock: first completed frame -> last.
        self.first_complete_at = None
        self.last_complete_at = None
        self.first_frame_saved = False
        self.error = None
        self.session_active = not WAIT_FOR_FRESH_VITIS_RUN
        self.ignored_old_packets = 0
        self.last_ignored_frame = None

    def initialize(self):
        """Bind synchronously so port-in-use errors are immediately visible."""
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4 * 1024 * 1024)
            sock.bind((self.host, self.port))
            sock.settimeout(0.2)
        except Exception:
            sock.close()
            raise
        self.socket = sock
        self.started_at = time.monotonic()
        stamp = datetime.now().strftime("%Y%m%d_%H%M%S_%f")
        self.session_dir = SCRIPT_DIR / "FFT_Captures" / stamp
        self.session_dir.mkdir(parents=True, exist_ok=True)

    def notify(self, message: str, level: str = "info"):
        if self.notifications.full():
            try:
                self.notifications.get_nowait()
            except queue.Empty:
                pass
        self.notifications.put((level, message))

    def _put_latest(self, frame):
        if self.frames_for_plot.full():
            try:
                self.frames_for_plot.get_nowait()
                self.display_overwrites += 1  # chart skip, NOT network packet loss
            except queue.Empty:
                pass
        self.frames_for_plot.put_nowait(frame)

    def _remove_expired(self, now: float):
        for key, value in list(self.pending.items()):
            if now - value["since"] > FRAME_TIMEOUT_S:
                self.pending.pop(key, None)
                with self.lock:
                    self.expired_frames += 1
                self.notify(f"Frame {key[2]} timeout — {len(value['chunks'])}/{value['count']} chunks", "warn")

    def snapshot(self) -> dict:
        with self.lock:
            now = time.monotonic()
            start = max(self.started_at or now, now - RATE_WINDOW_S)
            elapsed = max(1.0, now - start)
            recent_frames = sum(t >= start for t in self.frame_times)
            recent_bytes = sum(b for t, b in self.payload_history if t >= start)
            return {
                "packets": self.udp_packets,
                "valid": self.valid_packets,
                "invalid": self.invalid_packets,
                "duplicate": self.duplicate_chunks,
                "incomplete": self.expired_frames,
                "frames": self.completed_frames,
                "perf_elapsed": (self.last_complete_at - self.first_complete_at
                                 if self.first_complete_at is not None
                                 and self.last_complete_at is not None else None),
                "frame_id": self.last_frame_id,
                "source": self.source,
                "fps": recent_frames / elapsed,
                "mbps": (8 * recent_bytes) / (elapsed * 1e6),
                "pending": len(self.pending),
                "last_packet_time": self.last_packet_time,
                "last_frame_time": self.last_frame_time,
                "chart_skips": self.display_overwrites,
                "session_active": self.session_active,
                "ignored_old_packets": self.ignored_old_packets,
                "last_ignored_frame": self.last_ignored_frame,
            }

    def _handle_packet(self, packet, addr, pw, fw, nw, rb):
        now = time.monotonic()
        fid = chunk = count = off = total = None
        status = "INVALID"
        payload = b""
        if len(packet) >= HEADER.size:
            magic, fid, chunk, count, total, off = HEADER.unpack_from(packet)
            payload = packet[HEADER.size:]
            if (magic == MAGIC and total == FRAME_BYTES and count == 4
                    and chunk < count and off == chunk * CHUNK_BYTES
                    and len(payload) == min(CHUNK_BYTES, total - off)):
                status = "OK"
            else:
                status = "INVALID_FORMAT"
        else:
            status = "SHORT_HEADER"

        # Không nhận/lưu gói cũ khi FPGA đang stream từ một lần Run trước.
        # Frame ID bắt đầu từ 1 khi Vitis khởi động lại ứng dụng.
        if not self.session_active:
            if status != "OK":
                return
            if fid is None or fid < 1 or fid > NEW_RUN_MAX_FRAME_ID:
                with self.lock:
                    self.ignored_old_packets += 1
                    self.last_ignored_frame = fid
                return
            with self.lock:
                self.session_active = True
            self.notify(f"Vitis đã khởi động lại: nhận frame {fid} – bắt đầu đo", "success")
            print(f"NEW VITIS SESSION | first frame_id={fid}", flush=True)

        with self.lock:
            self.udp_packets += 1
            self.last_packet_time = now

        pw.writerow([datetime.now().isoformat(timespec="milliseconds"), addr[0], addr[1],
                     fid if fid is not None else "", (chunk+1) if chunk is not None else "",
                     count if count is not None else "", len(packet), len(payload),
                     off if off is not None else "", status])
        if status != "OK":
            with self.lock:
                self.invalid_packets += 1
            if self.invalid_packets < 4:
                self.notify(f"Ignored malformed UDP packet ({status})", "warn")
            return

        with self.lock:
            self.valid_packets += 1
            self.payload_history.append((now, len(payload)))
            while self.payload_history and self.payload_history[0][0] < now - RATE_WINDOW_S:
                self.payload_history.popleft()
        key = (addr[0], addr[1], fid)

        if key not in self.pending:
            if len(self.pending) >= MAX_PENDING:
                oldest = min(self.pending, key=lambda k: self.pending[k]["since"])
                self.pending.pop(oldest)
                with self.lock:
                    self.expired_frames += 1
                self.notify(f"Pending buffer full; evicted frame {oldest[2]}", "warn")
            self.pending[key] = {
                "since": now, "count": count,
                "chunks": set(), "data": bytearray(FRAME_BYTES)
            }

        item = self.pending[key]
        if chunk in item["chunks"]:
            with self.lock:
                self.duplicate_chunks += 1
            return
        item["data"][off:off + len(payload)] = payload
        item["chunks"].add(chunk)
        print(
            f"[NHAN] PKT {self.valid_packets:04d}/{TARGET_FRAMES * 4} | "
            f"FRAME {fid:03d}/{TARGET_FRAMES} | GOI {chunk + 1}/{count} | "
            f"{len(packet)}B | OK",
            flush=True,
        )
        if len(item["chunks"]) != 4:
            return

        raw = bytes(item["data"])
        del self.pending[key]
        decoded = parse_fft(raw)
        crc = f"{zlib.crc32(raw) & 0xFFFFFFFF:08X}"
        completed_at = time.perf_counter()
        with self.lock:
            if self.first_complete_at is None:
                self.first_complete_at = completed_at
            self.last_complete_at = completed_at
            self.completed_frames += 1
            self.last_frame_id = fid
            self.last_frame_time = now
            self.source = f"{addr[0]}:{addr[1]}"
            self.frame_times.append(now)
            while self.frame_times and self.frame_times[0] < now - RATE_WINDOW_S:
                self.frame_times.popleft()
            completed = self.completed_frames
        fw.writerow([datetime.now().isoformat(timespec="milliseconds"), fid,
                     f"{addr[0]}:{addr[1]}", 4, FRAME_BYTES, decoded["nonzero"],
                     decoded["peak_bin"], f"{decoded['bin128']:.4f}",
                     f"{decoded['bin896']:.4f}", crc])
        # Write every original IQ16 word, preserving exact received data.
        rb.write(struct.pack("<I", fid))
        rb.write(raw)
        if not self.first_frame_saved:
            (self.session_dir / "fft_first_frame.bin").write_bytes(raw)
            self.first_frame_saved = True
            self.notify("First valid FFT frame received and saved", "success")
        words = np.frombuffer(raw, dtype="<u4")
        for raw_index in np.flatnonzero(words):
            k = int(REVERSE[raw_index])
            value = decoded["spectrum"][k]
            nw.writerow([fid, int(raw_index), k, int(value.real), int(value.imag),
                         f"{abs(value):.4f}", f"0x{int(words[raw_index]):08X}"])
        self._put_latest((fid, decoded, raw))
        print(
            f"[FRAME OK] FRAME {fid:03d}/{TARGET_FRAMES} | DU 4/4 GOI | "
            f"BIN128={decoded['bin128']:.1f} | BIN896={decoded['bin896']:.1f}",
            flush=True,
        )
        if completed >= TARGET_FRAMES:
            # Rate from completion of frame 1 through completion of frame 500:
            # there are 499 frame-to-frame intervals, NOT 500 intervals.
            with self.lock:
                udp_count = self.udp_packets
                elapsed = self.last_complete_at - self.first_complete_at
                invalid = self.invalid_packets
                incomplete = self.expired_frames
            intervals = completed - 1
            fps = intervals / elapsed if elapsed > 0 else 0.0
            throughput_mbps = (intervals * FRAME_BYTES * 8 / elapsed / 1e6
                               if elapsed > 0 else 0.0)
            total_payload_bytes = completed * FRAME_BYTES
            report = ("\n========== FFT PERFORMANCE ==========\n"
                      f"FRAMES RECEIVED    : {completed}/{TARGET_FRAMES}\n"
                      f"UDP PACKETS        : {udp_count}\n"
                      f"DATA RECEIVED      : {total_payload_bytes} bytes\n"
                      f"MEASURED TIME      : {elapsed:.6f} s (frame 1 -> frame {completed})\n"
                      f"AVERAGE FPS        : {fps:.3f}\n"
                      f"PAYLOAD THROUGHPUT : {throughput_mbps:.6f} Mbps\n"
                      f"INVALID PACKETS    : {invalid}\n"
                      f"INCOMPLETE FRAMES  : {incomplete}\n"
                      "STATUS             : COMPLETE - END\n"
                      "=====================================\n"
                      "======================================================\n"
                      f">>> BEN NHAN (PC): DA NHAN XONG {completed}/{TARGET_FRAMES} FRAME ({udp_count}/{TARGET_FRAMES * 4} GOI UDP) <<<\n"
                      ">>> TRANG THAI BEN NHAN: DA XONG - HOAN THANH! <<<\n"
                      "======================================================\n")
            print(report, flush=True)
            # Persist the measurements after the GUI closes.
            try:
                (self.session_dir / "fft_performance.txt").write_text(
                    report, encoding="utf-8")
            except OSError as exc:
                print(f"WARNING: CANNOT SAVE PERFORMANCE: {exc}", flush=True)
            self.notify(f"DA NHAN DU {TARGET_FRAMES} FRAME - END", "success")
            self.stop_flag.set()

    def run(self):
        try:
            with ((self.session_dir / "udp_packets.csv").open("w", newline="", encoding="utf-8") as pf,
                  (self.session_dir / "fft_frames.csv").open("w", newline="", encoding="utf-8") as ff,
                  (self.session_dir / "fft_nonzero_bins.csv").open("w", newline="", encoding="utf-8") as nf,
                  (self.session_dir / "fft_frames.bin").open("wb") as rb):
                pw, fw, nw = csv.writer(pf), csv.writer(ff), csv.writer(nf)
                pw.writerow(["timestamp", "ip", "port", "frame_id", "chunk", "chunk_count",
                             "udp_bytes", "payload_bytes", "offset", "status"])
                fw.writerow(["timestamp", "frame_id", "source", "chunks", "raw_bytes",
                             "nonzero_bins", "peak_bin", "mag128", "mag896", "crc32"])
                nw.writerow(["frame_id", "raw_index", "fft_bin", "real_i16", "imag_i16",
                             "magnitude", "raw_u32"])
                last_flush = time.monotonic()
                while not self.stop_flag.is_set():
                    try:
                        packet, addr = self.socket.recvfrom(65535)
                    except socket.timeout:
                        self._remove_expired(time.monotonic())
                        continue
                    except OSError:
                        if not self.stop_flag.is_set():
                            raise
                        break
                    self._handle_packet(packet, addr, pw, fw, nw, rb)
                    if time.monotonic() - last_flush > 1.0:
                        pf.flush(); ff.flush(); nf.flush(); rb.flush()
                        last_flush = time.monotonic()
                    if self.udp_packets % 128 == 0:
                        self._remove_expired(time.monotonic())
        except Exception as exc:
            self.error = str(exc)
            self.notify(f"Receiver stopped: {exc}", "error")
        finally:
            if self.socket:
                try:
                    self.socket.close()
                except OSError:
                    pass

    def stop(self):
        self.stop_flag.set()
        if self.socket:
            try:
                self.socket.close()
            except OSError:
                pass
        if self.is_alive():
            self.join(timeout=1.0)


class Metric(tk.Frame):
    def __init__(self, parent, title, value="—", accent=BLUE):
        super().__init__(parent, bg=PANEL, highlightthickness=1,
                         highlightbackground=STROKE, bd=0)
        self.grid_propagate(False)
        self.configure(height=92)
        tk.Frame(self, bg=accent, width=3).pack(side="left", fill="y")
        inside = tk.Frame(self, bg=PANEL)
        inside.pack(side="left", fill="both", expand=True, padx=15, pady=12)
        tk.Label(inside, text=title.upper(), bg=PANEL, fg=MUTED,
                 font=("Segoe UI", 9, "bold"), anchor="w").pack(fill="x")
        self.value = tk.Label(inside, text=value, bg=PANEL, fg=TEXT,
                              font=("Segoe UI Semibold", 21), anchor="w")
        self.value.pack(fill="x", pady=(3, 0))

    def set(self, value, color=None):
        self.value.configure(text=str(value), fg=color or TEXT)


class Dashboard:
    def __init__(self):
        self.root = tk.Tk()
        self.root.title("ARTY A7 | FFT Live Signal Monitor")
        self.root.configure(bg=BG)
        screen_w = self.root.winfo_screenwidth()
        screen_h = self.root.winfo_screenheight()
        window_w = min(1510, max(980, screen_w - 42))
        window_h = min(935, max(700, screen_h - 85))
        self.root.geometry(f"{window_w}x{window_h}")
        self.root.minsize(min(1130, window_w), min(780, window_h))
        self.root.protocol("WM_DELETE_WINDOW", self.close)
        self.worker = None
        self.last_result = None
        self.last_fid = None
        self.last_plot = 0.0
        self.pending_chart_frame = None
        self.chart_paused = False
        self.finished = False
        self.closed = False
        self.sweep_pos = -17
        self._build_layout()
        self.root.after(300, self.start_receive)  # Listen automatically before Vitis starts.
        self.root.after(GUI_REFRESH_MS, self._tick)

    def _button(self, parent, label, command, primary=False):
        return tk.Button(parent, text=label, command=command,
                         bg=BLUE if primary else PANEL,
                         fg=BG if primary else TEXT,
                         activebackground="#7DBAFF" if primary else "#203451",
                         activeforeground=BG if primary else TEXT,
                         relief="flat", borderwidth=0, padx=17, pady=10,
                         cursor="hand2", font=("Segoe UI", 10, "bold"),
                         highlightthickness=0)

    def _build_layout(self):
        # Header and action bar.
        head = tk.Frame(self.root, bg=BG)
        head.pack(fill="x", padx=27, pady=(20, 14))
        left = tk.Frame(head, bg=BG)
        left.pack(side="left", fill="x", expand=True)
        tk.Label(left, text="ARTY A7  /  FFT SIGNAL MONITOR", bg=BG, fg=TEXT,
                 font=("Segoe UI Semibold", 23), anchor="w").pack(anchor="w")
        tk.Label(left, text="1024-POINT FFT   •   IQ16 COMPLEX   •   BIT-REVERSED OUTPUT   •   UDP :8080",
                 bg=BG, fg=MUTED, font=("Consolas", 10), anchor="w").pack(anchor="w", pady=(5, 0))
        right = tk.Frame(head, bg=BG)
        right.pack(side="right", padx=(14, 0))
        self.state_dot = tk.Label(right, text="●", fg=AMBER, bg=BG,
                                  font=("Segoe UI", 19))
        self.state_dot.pack(side="left", padx=(0, 6))
        self.state = tk.Label(right, text="INITIALIZING", bg=BG, fg=MUTED,
                              font=("Segoe UI", 11, "bold"), width=15, anchor="w")
        self.state.pack(side="left")
        tk.Frame(self.root, bg=STROKE, height=1).pack(fill="x", padx=27)

        controls = tk.Frame(self.root, bg=BG)
        controls.pack(fill="x", padx=27, pady=(14, 13))
        tk.Label(controls, text="LIVE FFT DASHBOARD", bg=BG, fg=BLUE,
                 font=("Segoe UI", 10, "bold")).pack(side="left")
        self.pause_btn = self._button(controls, "TẠM DỪNG BIỂU ĐỒ", self.toggle_pause)
        self.pause_btn.pack(side="right", padx=(9, 0))
        self.stop_btn = self._button(controls, "DỪNG NHẬN", self.toggle_receiving)
        self.stop_btn.pack(side="right", padx=(9, 0))
        self.save_btn = self._button(controls, "LƯU ẢNH", self.save_snapshot, primary=True)
        self.save_btn.pack(side="right", padx=(9, 0))
        self._button(controls, "MỞ FRAME ĐÃ LƯU", self.load_capture).pack(side="right", padx=(9, 0))

        cards = tk.Frame(self.root, bg=BG)
        cards.pack(fill="x", padx=27, pady=(0, 17))
        for col in range(6):
            cards.grid_columnconfigure(col, weight=1, uniform="cards")
        specs = [
            ("FRAME HIỆN TẠI", "—", BLUE),
            ("FRAME ĐÃ NHẬN", "0", TEAL),
            ("GÓI UDP", "0", VIOLET),
            ("BIN 128  |X|", "—", BLUE),
            ("BIN 896  |X|", "—", CORAL),
            ("TỐC ĐỘ NHẬN", "— fps", SUCCESS),
        ]
        self.metrics = {}
        for i, (title, value, accent) in enumerate(specs):
            card = Metric(cards, title, value, accent)
            card.grid(row=0, column=i, sticky="ew", padx=(0 if i == 0 else 5, 0 if i == 5 else 5))
            self.metrics[i] = card

        chart_wrap = tk.Frame(self.root, bg=PANEL, highlightthickness=1,
                              highlightbackground=STROKE)
        chart_wrap.pack(fill="both", expand=True, padx=27, pady=(0, 14))
        self.fig = Figure(figsize=(11.5, 5.0), dpi=100, facecolor=PANEL)
        grid = self.fig.add_gridspec(2, 2, left=0.058, right=0.975, bottom=0.09,
                                     top=0.93, hspace=0.42, wspace=0.19)
        self.ax_linear = self.fig.add_subplot(grid[0, 0])
        self.ax_db = self.fig.add_subplot(grid[0, 1])
        self.ax_time = self.fig.add_subplot(grid[1, 0])
        self.ax_zoom = self.fig.add_subplot(grid[1, 1])
        self.axes = (self.ax_linear, self.ax_db, self.ax_time, self.ax_zoom)
        for ax in self.axes:
            ax.set_facecolor(CHART)
            ax.grid(True, linewidth=0.6, alpha=0.30, color="#64748B")
            ax.set_axisbelow(True)
            ax.tick_params(axis="both", colors=MUTED, labelsize=9)
            for spine in ax.spines.values():
                spine.set_color(STROKE)
            ax.xaxis.label.set_color(MUTED)
            ax.yaxis.label.set_color(MUTED)
            ax.title.set_color(TEXT)
        bins = np.arange(N)
        self.line_linear, = self.ax_linear.plot(bins, np.zeros(N), color=BLUE, linewidth=1.5)
        self.line_db, = self.ax_db.plot(bins, np.full(N, -90), color=VIOLET, linewidth=1.25)
        self.db_markers = self.ax_db.scatter([], [], color=VIOLET, s=22, zorder=4)
        self.peak_markers = self.ax_linear.scatter([128, 896], [0, 0], s=56,
                                                    color=TEAL, zorder=6, edgecolors=PANEL)
        self.line_time, = self.ax_time.plot(bins, np.zeros(N), color=TEAL, linewidth=0.8)
        self.line_zoom, = self.ax_zoom.plot(np.arange(64), np.zeros(64), color=CORAL,
                                           linewidth=1.8, marker="o", markersize=3.2)
        # Vạch quét chỉ là chỉ báo frame đang được cập nhật, không chỉnh sửa mẫu FFT.
        self.sweep_full = self.ax_time.axvline(0, color=AMBER, linewidth=1.4,
                                              linestyle="--", alpha=0.85, visible=False)
        self.sweep_zoom = self.ax_zoom.axvline(0, color=AMBER, linewidth=1.4,
                                              linestyle="--", alpha=0.85, visible=False)
        for k in (128, 896):
            self.ax_linear.axvline(k, color=BLUE, alpha=0.24, linewidth=0.8, linestyle="--")
        self.ax_linear.set(title="01  FFT SPECTRUM / LINEAR", xlabel="Frequency bin (k)",
                           ylabel="Magnitude |X[k]|", xlim=(0, N - 1), ylim=(0, 3350))
        self.ax_db.set(title="02  FFT SPECTRUM / RELATIVE dB", xlabel="Frequency bin (k)",
                       ylabel="Relative magnitude (dB)", xlim=(0, N - 1), ylim=(-95, 4))
        self.ax_time.set(title="03  IFFT RECONSTRUCTION / 1024 SAMPLES",
                         xlabel="Sample index (n)", ylabel="Amplitude (scaled)",
                         xlim=(0, N - 1), ylim=(-7, 7))
        self.ax_zoom.set(title="04  IFFT ZOOM / FIRST 64 SAMPLES",
                         xlabel="Sample index (n)", ylabel="Amplitude (scaled)",
                         xlim=(0, 63), ylim=(-7, 7))
        for ax in self.axes:
            ax.xaxis.set_major_locator(MaxNLocator(nbins=7, integer=True))
            ax.yaxis.set_major_locator(MaxNLocator(nbins=6))
        self.placeholder = [ax.text(0.5, 0.49, "WAITING FOR FFT DATA", ha="center", va="center",
                                    color=MUTED, alpha=0.55, fontsize=12, transform=ax.transAxes)
                            for ax in self.axes]
        self.chart_canvas = FigureCanvasTkAgg(self.fig, master=chart_wrap)
        self.chart_canvas.draw()
        self.chart_canvas.get_tk_widget().pack(fill="both", expand=True, padx=10, pady=8)

        details = tk.Frame(self.root, bg=BG)
        details.pack(fill="x", padx=27, pady=(0, 8))
        self.detail_line = tk.Label(details, text="Chưa có frame hoàn chỉnh  •  Đang chờ FPGA gửi dữ liệu",
                                    bg=BG, fg=TEXT, font=("Consolas", 10), anchor="w")
        self.detail_line.pack(side="left", fill="x", expand=True)
        self.quality_line = tk.Label(details, text="INCOMPLETE: 0   •   INVALID: 0   •   0.000 Mbps",
                                     bg=BG, fg=MUTED, font=("Consolas", 10))
        self.quality_line.pack(side="right")
        footer = tk.Frame(self.root, bg=PANEL, height=36, highlightthickness=1,
                          highlightbackground=STROKE)
        footer.pack(fill="x", padx=27, pady=(0, 17))
        self.notice = tk.Label(footer, text="  Ready to listen on UDP 0.0.0.0:8080",
                               bg=PANEL, fg=MUTED, font=("Segoe UI", 10), anchor="w")
        self.notice.pack(side="left", fill="x", expand=True, padx=8, pady=7)
        tk.Label(footer, text="FFT1   |   4096 B/FRAME   |   4 CHUNKS", bg=PANEL,
                 fg=MUTED, font=("Consolas", 9)).pack(side="right", padx=14)

    def _set_state(self, label: str, color: str):
        self.state.configure(text=label, fg=color)
        self.state_dot.configure(fg=color)

    def _notice(self, message: str, level: str = "info"):
        colors = {"info": MUTED, "warn": AMBER, "error": CORAL, "success": SUCCESS}
        self.notice.configure(text="  " + message, fg=colors.get(level, MUTED))

    def _clear_charts(self):
        self.last_result = None
        self.last_fid = None
        self.last_plot = 0.0
        self.pending_chart_frame = None
        self.sweep_pos = -17
        self.line_linear.set_ydata(np.zeros(N))
        self.line_db.set_ydata(np.full(N, -90.0))
        self.line_time.set_ydata(np.zeros(N))
        self.line_zoom.set_ydata(np.zeros(64))
        self.peak_markers.set_offsets(np.empty((0, 2)))
        self.db_markers.set_offsets(np.empty((0, 2)))
        self.sweep_full.set_visible(False)
        self.sweep_zoom.set_visible(False)
        for t in self.placeholder:
            t.set_visible(True)
        for i in (0, 3, 4):
            self.metrics[i].set("—")
        self.metrics[1].set("0")
        self.metrics[2].set("0")
        self.metrics[5].set("0.0 fps")
        self.detail_line.configure(text="Chờ Vitis Run/Restart – chưa nhận frame của phiên mới")
        self.chart_canvas.draw_idle()

    def start_receive(self):
        if self.closed or (self.worker is not None and self.worker.is_alive()):
            return
        candidate = FFTReceiver()
        try:
            candidate.initialize()
            candidate.start()
        except OSError as exc:
            print(
                "\n[LOI] CONG UDP 8080 DANG BI CHIEM BOI CUA SO PYTHON KHAC!\n"
                "Hay tat het cac terminal Python cu (bieu tuong thung rac o goc phai VS Code) roi chay lai.\n"
                f"Chi tiet: {exc}\n",
                flush=True,
            )
            self._set_state("PORT IN USE", CORAL)
            self._notice(f"Không thể mở UDP :8080: {exc}", "error")
            messagebox.showerror("UDP port 8080", "Cổng UDP 8080 đang được sử dụng.\n"
                                 "Hãy dừng receive_fft.py cũ rồi nhấn BẮT ĐẦU NHẬN.\n\n"
                                 + str(exc))
            return
        except Exception as exc:
            self._set_state("ERROR", CORAL)
            self._notice(str(exc), "error")
            return
        self._clear_charts()
        self.worker = candidate
        self.stop_btn.configure(text="DỪNG NHẬN")
        self._set_state("WAITING VITIS", AMBER)
        self._notice("Đang chờ Vitis chạy lại từ frame 1. Gói từ phiên cũ sẽ bị bỏ qua.")
        print("ARTY A7 FFT DASHBOARD | UDP 0.0.0.0:8080 | "
              f"Capture folder: {candidate.session_dir}", flush=True)

    def stop_receive(self):
        if self.worker is not None:
            worker = self.worker
            worker.stop()
            stat = worker.snapshot()
            self._notice(f"Đã dừng: {stat['frames']} frame, {stat['packets']} UDP. "
                         f"Dữ liệu: {worker.session_dir}", "success")
            print(f"STOP | complete={stat['frames']} | udp={stat['packets']} | "
                  f"incomplete={stat['incomplete']} | invalid={stat['invalid']}", flush=True)
            self.worker = None
        self._set_state("STOPPED", MUTED)
        self.stop_btn.configure(text="BẮT ĐẦU NHẬN")

    def toggle_receiving(self):
        if self.worker is not None and self.worker.is_alive():
            self.stop_receive()
        elif self.worker is not None:
            self.stop_receive()
        else:
            self.start_receive()

    def toggle_pause(self):
        self.chart_paused = not self.chart_paused
        self.pause_btn.configure(text="TIẾP TỤC BIỂU ĐỒ" if self.chart_paused else "TẠM DỪNG BIỂU ĐỒ")
        if self.chart_paused:
            self._notice("Tạm dừng biểu đồ; chương trình vẫn nhận và lưu toàn bộ frame", "info")
        else:
            self._notice("Đã tiếp tục cập nhật biểu đồ theo dữ liệu FFT mới", "success")

    def _draw_frame(self, fid, result, source=""):
        self.last_result = result
        self.last_fid = fid
        for t in self.placeholder:
            t.set_visible(False)
        mag = result["magnitude"]
        self.line_linear.set_ydata(mag)
        self.peak_markers.set_offsets(np.array([[128, mag[128]], [896, mag[896]]]))
        self.ax_linear.set_ylim(0, max(100.0, float(mag.max()) * 1.17))
        self.line_db.set_ydata(result["db"])
        nz = np.flatnonzero(mag)
        self.db_markers.set_offsets(np.column_stack((nz, result["db"][nz]))
                                    if len(nz) else np.empty((0, 2)))
        wave = result["wave"]
        self.line_time.set_ydata(wave)
        self.line_zoom.set_ydata(wave[:64])
        self.sweep_pos = (self.sweep_pos + 17) % N
        x = self.sweep_pos
        self.sweep_full.set_xdata([x, x])
        self.sweep_zoom.set_xdata([x % 64, x % 64])
        self.sweep_full.set_visible(True)
        self.sweep_zoom.set_visible(True)
        limit = max(1.0, float(np.max(np.abs(wave))) * 1.22)
        self.ax_time.set_ylim(-limit, limit)
        self.ax_zoom.set_ylim(-limit, limit)
        self.metrics[0].set(fid)
        self.metrics[3].set(f"{result['bin128']:.1f}")
        self.metrics[4].set(f"{result['bin896']:.1f}")
        self.detail_line.configure(text=(f"FRAME {fid}  •  FFT 1024  •  4096 bytes  •  "
                                         f"NONZERO {result['nonzero']}  •  PEAK {result['peak_bin']}  •  {source}"))
        self.chart_canvas.draw_idle()

    def _tick(self):
        if self.closed:
            return
        try:
            now = time.monotonic()
            if self.worker is not None:
                worker = self.worker
                while True:
                    try:
                        level, message = worker.notifications.get_nowait()
                    except queue.Empty:
                        break
                    self._notice(message, level)
                stats = worker.snapshot()
                self.metrics[1].set(f"{stats['frames']:,}")
                self.metrics[2].set(f"{stats['packets']:,}")
                if not self.finished:
                    self.metrics[5].set(f"{stats['fps']:.1f} fps")
                    self.quality_line.configure(text=(f"INCOMPLETE: {stats['incomplete']}   •   "
                                                      f"INVALID: {stats['invalid']}   •   "
                                                      f"{stats['mbps']:.3f} Mbps"))
                if stats["frames"] >= TARGET_FRAMES:
                    self._set_state("DA NHAN XONG", SUCCESS)
                elif worker.error:
                    self._set_state("RX ERROR", CORAL)
                    self._notice(worker.error, "error")
                elif not stats["session_active"]:
                    self._set_state("WAITING VITIS", AMBER)
                elif stats["last_frame_time"] is None:
                    self._set_state("LISTENING", AMBER)
                elif now - stats["last_frame_time"] < 2.5:
                    self._set_state("RECEIVING", SUCCESS)
                else:
                    self._set_state("NO NEW DATA", AMBER)

                latest = None
                while True:
                    try:
                        latest = worker.frames_for_plot.get_nowait()
                    except queue.Empty:
                        break
                if latest is not None:
                    self.pending_chart_frame = latest
                if (self.pending_chart_frame is not None and not self.chart_paused
                        and (now - self.last_plot >= PLOT_PERIOD_S
                             or stats["frames"] >= TARGET_FRAMES)):
                    fid, processed, _raw = self.pending_chart_frame
                    self._draw_frame(fid, processed, stats["source"])
                    self.last_plot = now
                    self.pending_chart_frame = None
                if stats["frames"] >= TARGET_FRAMES and not self.finished:
                    self.finished = True
                    self._set_state("DA NHAN XONG", SUCCESS)
                    elapsed = stats["perf_elapsed"]
                    if elapsed is not None and elapsed > 0:
                        intervals = stats["frames"] - 1
                        avg_fps = intervals / elapsed
                        avg_mbps = intervals * FRAME_BYTES * 8 / elapsed / 1e6
                        self.metrics[5].set(f"{avg_fps:.1f} fps")
                        self.quality_line.configure(
                            text=f"DA XONG  |  {elapsed:.3f} s  |  {avg_fps:.2f} fps  |  {avg_mbps:.3f} Mbps")
                    self._notice(
                        f"BEN NHAN (PC): DA NHAN XONG {TARGET_FRAMES}/{TARGET_FRAMES} FRAME "
                        f"({stats['packets']}/{TARGET_FRAMES * 4} GOI UDP) — HOAN THANH!",
                        "success",
                    )
                    # Save the last four FFT/IFFT plots before exiting.
                    try:
                        output = worker.session_dir / "FFT_Final_2000_Frames.png"
                        self.fig.savefig(output, dpi=170, facecolor=PANEL)
                        print(f"SAVED FINAL CHARTS: {output}", flush=True)
                    except Exception as exc:
                        print(f"WARNING: COULD NOT SAVE CHARTS: {exc}", flush=True)
                    if AUTO_EXIT_ON_COMPLETE:
                        self.root.after(1800, self.close)
                if not worker.is_alive() and worker.error is None and not worker.stop_flag.is_set():
                    self._set_state("DISCONNECTED", CORAL)
            self.root.after(GUI_REFRESH_MS, self._tick)
        except tk.TclError:
            pass
        except Exception as exc:
            self._notice(f"GUI update error: {exc}", "error")
            self.root.after(GUI_REFRESH_MS, self._tick)

    def load_capture(self):
        name = filedialog.askopenfilename(
            title="Mở FFT frame từ file đã nhận", initialdir=str(SCRIPT_DIR),
            filetypes=[("Captured FFT binary", "*.bin"), ("All files", "*")]
        )
        if not name:
            return
        try:
            data = Path(name).read_bytes()
            if len(data) == FRAME_BYTES:
                fid, raw = "FILE", data
            elif len(data) >= FRAME_BYTES + 4 and len(data) % (FRAME_BYTES + 4) == 0:
                fid, = struct.unpack_from("<I", data, len(data) - FRAME_BYTES - 4)
                raw = data[-FRAME_BYTES:]
            else:
                raise ValueError("File phải là fft_first_frame.bin (4096 B) hoặc "
                                 "fft_frames.bin (4100 B / frame)")
            result = parse_fft(raw)
            self._draw_frame(fid, result, "FILE PREVIEW")
            self._notice(f"Đã mở frame lưu từ: {Path(name).name}", "success")
        except Exception as exc:
            messagebox.showerror("Không mở được FFT", str(exc))

    def save_snapshot(self):
        if self.last_result is None:
            messagebox.showinfo("Chưa có dữ liệu", "Chưa có FFT frame để lưu hình. "
                                "Hãy nhận dữ liệu hoặc mở fft_first_frame.bin.")
            return
        default_name = (f"ArtyA7_FFT_Frame_{self.last_fid}_"
                        f"{datetime.now():%Y%m%d_%H%M%S}.png")
        filename = filedialog.asksaveasfilename(
            defaultextension=".png", initialfile=default_name,
            filetypes=[("PNG image", "*.png")], title="Lưu ảnh dashboard"
        )
        if not filename:
            return
        try:
            # On Windows this includes KPI cards, charts and live status.
            from PIL import ImageGrab
            self.root.update_idletasks()
            x = self.root.winfo_rootx()
            y = self.root.winfo_rooty()
            w = self.root.winfo_width()
            h = self.root.winfo_height()
            ImageGrab.grab(bbox=(x, y, x + w, y + h)).save(filename)
            self._notice(f"Đã lưu ảnh toàn bộ dashboard: {Path(filename).name}", "success")
        except Exception:
            # Fallback for environments without desktop screen capture.
            self.fig.savefig(filename, dpi=180, facecolor=PANEL)
            self._notice(f"Đã lưu ảnh bốn biểu đồ: {Path(filename).name}", "success")

    def close(self):
        self.closed = True
        if self.worker is not None:
            self.worker.stop()
            self.worker = None
        self.root.destroy()

    def run(self):
        self.root.mainloop()


if __name__ == "__main__":
    Dashboard().run()
