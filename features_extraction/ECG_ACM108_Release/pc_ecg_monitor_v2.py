#!/usr/bin/env python3
"""Pro Live ECG UART Monitor & AI Analyzer for ACG525 + ACM108 + AD8232.

Features:
  - Dedicated background thread for lock-free UART decoding & batched CSV logging
  - Dual CSV export: raw/scaled waveform samples + Q4.12 AI window feature vectors
  - Real-time waveform plotting with R-peak / arrhythmia visual markers & FPS/Hz telemetry
  - Interactive shortcuts: [Space] Pause/Resume plot, [C] Clear buffers, [S] Save PNG snapshot

Protocol (115200 bps, 8N1):
  - TYPE 0x02 (7 bytes):  [0xE7, 0xA5, 0x02, 0x02, raw_adc(u8), scaled_ecg(s8), chk]
  - TYPE 0x01 (33 bytes): [0xE7, 0xA5, 0x01, 28, win_idx(u16), f0..f11(12x s16 Q4.12),
                           class_code(u8), flags(u8), chk]
"""
import argparse
import csv
import queue
import struct
import threading
import time
from collections import deque
from dataclasses import dataclass, field
from pathlib import Path
from typing import Dict, List, Optional, Tuple

SYNC1 = 0xE7
SYNC2 = 0xA5
TYPE_RES = 0x01
TYPE_SMP = 0x02
FS_HZ = 360.0
BASELINE_ADC = 169

FEATURE_NAMES = [
    "f_rms", "f_var", "f_peak", "f_zc", "f_ptp", "f_crest",
    "f_half_ratio", "f_max", "f_rr", "f_rr_prev", "f_rr_ratio", "f_rr_diff",
]

# Tùy chỉnh ánh xạ 4 lớp theo dataset huấn luyện của bạn (MIT-BIH)
CLASS_LABELS: Dict[int, Tuple[str, str]] = {
    0: ("Normal (N)", "#1b8a3d"),
    1: ("SVEB (S)", "#d97706"),
    2: ("VEB / PVC (V)", "#dc2626"),
    3: ("Fusion / Other (F/Q)", "#7c3aed"),
}


@dataclass
class MonitorStats:
    samples_received: int = 0
    windows_received: int = 0
    bad_checksums: int = 0
    resync_drops: int = 0
    actual_fs_hz: float = 0.0
    tx_sent: int = 0
    tx_total: int = 0
    class_counts: Dict[int, int] = field(default_factory=dict)


def load_hex_samples(path: str) -> bytes:
    """Load 1-byte-per-line two's-complement hex tokens (e.g. input_data.txt) into bytes."""
    p = Path(path)
    if not p.is_file():
        raise FileNotFoundError(f"Khong tim thay file TX hex: {p}")

    out = bytearray()
    with p.open("r", encoding="utf-8") as fh:
        for lineno, raw_line in enumerate(fh, start=1):
            line = raw_line.split("#", 1)[0].split("//", 1)[0].strip()
            if not line:
                continue
            for tok in line.split():
                try:
                    val = int(tok, 16)
                except ValueError as exc:
                    raise ValueError(f"Dong {lineno} trong {p.name} khong phai hex hop le: {tok!r}") from exc
                if not (0 <= val <= 0xFF):
                    raise ValueError(f"Dong {lineno} trong {p.name} vuot qua 1 byte (0x00..0xFF): {tok!r}")
                out.append(val)

    if not out:
        raise ValueError(f"File {p.name} khong chua mau hex nao.")
    return bytes(out)


class DualFrameDecoder:
    """Streaming resync decoder for TYPE 0x01 (33B) & TYPE 0x02 (7B) frames."""

    def __init__(self):
        self.buf = bytearray()
        self.resync_drops = 0
        self.bad_checksums = 0

    def feed(self, data: bytes) -> List[Tuple[str, dict]]:
        self.buf.extend(data)
        packets = []

        while len(self.buf) >= 4:
            idx = self.buf.find(bytes((SYNC1, SYNC2)))
            if idx < 0:
                keep = 1 if self.buf and self.buf[-1] == SYNC1 else 0
                self.resync_drops += len(self.buf) - keep
                self.buf = self.buf[-keep:] if keep else bytearray()
                break
            if idx > 0:
                self.resync_drops += idx
                del self.buf[:idx]

            if len(self.buf) < 4:
                break

            ptype = self.buf[2]
            plen = self.buf[3]

            if ptype == TYPE_RES and plen == 28:
                total_len = 33
            elif ptype == TYPE_SMP and plen == 2:
                total_len = 7
            else:
                self.resync_drops += 1
                del self.buf[0]
                continue

            if len(self.buf) < total_len:
                break

            frame = bytes(self.buf[:total_len])
            exp_chk = sum(frame[2:-1]) & 0xFF
            if frame[-1] != exp_chk:
                self.bad_checksums += 1
                del self.buf[0]
                continue

            del self.buf[:total_len]
            if ptype == TYPE_SMP:
                raw_adc = frame[4]
                scaled_ecg = struct.unpack("<b", frame[5:6])[0]
                packets.append(("sample", {"raw": raw_adc, "scaled": scaled_ecg}))
            else:
                win_idx = struct.unpack("<H", frame[4:6])[0]
                feats_q = struct.unpack("<12h", frame[6:30])
                feats = {name: val / 4096.0 for name, val in zip(FEATURE_NAMES, feats_q)}
                cls = frame[30]
                flags = frame[31]
                packets.append((
                    "result",
                    {
                        "win_index": win_idx,
                        "class_code": cls,
                        "flags": flags,
                        "features_q": feats_q,
                        "features": feats,
                    },
                ))

        return packets


class SerialReaderWorker(threading.Thread):
    """Background thread handling UART I/O, decoding, and batched CSV logging."""

    def __init__(
        self,
        port: str,
        baud: int,
        sample_queue: Optional[queue.Queue],
        result_queue: queue.Queue,
        stats: MonitorStats,
        save_prefix: Optional[str] = None,
        tx_bytes: Optional[bytes] = None,
        tx_rate: float = 360.0,
        tx_loop: bool = False,
    ):
        super().__init__(daemon=True)
        self.port = port
        self.baud = baud
        self.sample_queue = sample_queue
        self.result_queue = result_queue
        self.stats = stats
        self.save_prefix = save_prefix
        self.tx_bytes = tx_bytes
        self.tx_rate = max(1.0, float(tx_rate))
        self.tx_loop = tx_loop
        self.stop_event = threading.Event()
        self.error: Optional[str] = None

    def stop(self):
        self.stop_event.set()

    def run(self):
        import serial

        smp_file = res_file = None
        smp_writer = res_writer = None
        smp_batch = []

        if self.save_prefix:
            base = Path(self.save_prefix)
            base.parent.mkdir(parents=True, exist_ok=True)
            smp_path = base.with_name(f"{base.name}_samples.csv")
            res_path = base.with_name(f"{base.name}_ai_windows.csv")

            smp_file = smp_path.open("w", newline="", encoding="utf-8")
            smp_writer = csv.writer(smp_file)
            smp_writer.writerow(["elapsed_s", "sample_idx", "raw_adc", "scaled_ecg"])

            res_file = res_path.open("w", newline="", encoding="utf-8")
            res_writer = csv.writer(res_file)
            res_writer.writerow([
                "elapsed_s", "win_index", "at_sample_idx",
                "class_code", "class_label", "bpm", "flags", *FEATURE_NAMES,
            ])

        dec = DualFrameDecoder()
        t_start = time.monotonic()
        rate_t0 = t_start
        rate_samples = 0
        tx_pos = 0
        tx_interval = 1.0 / self.tx_rate if self.tx_bytes else 0.0
        next_tx_t = t_start + 0.35  # Cho FPGA khoi tao APB & bo dem xong
        tx_done_notified = False
        if self.tx_bytes:
            self.stats.tx_total = len(self.tx_bytes)

        try:
            with serial.Serial(
                port=self.port,
                baudrate=self.baud,
                timeout=0.002 if self.tx_bytes else 0.02,
                write_timeout=0.05,
            ) as ser:
                ser.reset_input_buffer()
                while not self.stop_event.is_set():
                    now = time.monotonic()
                    if self.tx_bytes and (self.tx_loop or tx_pos < len(self.tx_bytes)):
                        burst = 0
                        while now >= next_tx_t and burst < 8:
                            ser.write(self.tx_bytes[tx_pos:tx_pos + 1])
                            tx_pos += 1
                            self.stats.tx_sent += 1
                            next_tx_t += tx_interval
                            burst += 1
                            if tx_pos >= len(self.tx_bytes):
                                if self.tx_loop:
                                    tx_pos = 0
                                else:
                                    if not tx_done_notified:
                                        print(f"[TX] Da gui xong {len(self.tx_bytes)} mau qua UART RX.")
                                        tx_done_notified = True
                                    break
                        if now - next_tx_t > 0.2:
                            next_tx_t = now + tx_interval

                    chunk = ser.read(ser.in_waiting or (1 if self.tx_bytes else 64))
                    now = time.monotonic()
                    elapsed = now - t_start

                    if chunk:
                        for kind, payload in dec.feed(chunk):
                            if kind == "sample":
                                idx = self.stats.samples_received
                                self.stats.samples_received += 1
                                rate_samples += 1

                                if self.sample_queue is not None:
                                    try:
                                        self.sample_queue.put_nowait((idx, payload["raw"], payload["scaled"]))
                                    except queue.Full:
                                        pass

                                if smp_writer:
                                    smp_batch.append((f"{elapsed:.4f}", idx, payload["raw"], payload["scaled"]))
                                    if len(smp_batch) >= 180:  # Flush mỗi ~0.5 giây
                                        smp_writer.writerows(smp_batch)
                                        smp_batch.clear()
                            else:
                                self.stats.windows_received += 1
                                cls = payload["class_code"]
                                self.stats.class_counts[cls] = self.stats.class_counts.get(cls, 0) + 1
                                payload["at_sample_idx"] = self.stats.samples_received
                                payload["elapsed_s"] = elapsed

                                f = payload["features"]
                                rr_s = f["f_rr"]
                                bpm = (60.0 / rr_s) if rr_s > 0.2 else 0.0
                                payload["bpm"] = bpm

                                try:
                                    self.result_queue.put_nowait(payload)
                                except queue.Full:
                                    try:
                                        self.result_queue.get_nowait()
                                    except queue.Empty:
                                        pass
                                    try:
                                        self.result_queue.put_nowait(payload)
                                    except queue.Full:
                                        pass

                                if res_writer:
                                    lbl = CLASS_LABELS.get(cls, (f"Unknown({cls})", "#333333"))[0]
                                    res_writer.writerow([
                                        f"{elapsed:.4f}",
                                        payload["win_index"],
                                        payload["at_sample_idx"],
                                        cls,
                                        lbl,
                                        f"{bpm:.2f}",
                                        f"0x{payload['flags']:02X}",
                                        *[f"{f[k]:.6f}" for k in FEATURE_NAMES],
                                    ])
                                    res_file.flush()

                        self.stats.bad_checksums = dec.bad_checksums
                        self.stats.resync_drops = dec.resync_drops

                    # Cập nhật tần số lấy mẫu thực tế mỗi 1 giây
                    if now - rate_t0 >= 1.0:
                        self.stats.actual_fs_hz = rate_samples / (now - rate_t0)
                        rate_t0 = now
                        rate_samples = 0

        except Exception as exc:
            self.error = str(exc)
        finally:
            if smp_writer and smp_batch:
                smp_writer.writerows(smp_batch)
            if smp_file:
                smp_file.close()
            if res_file:
                res_file.close()


def format_result_line(res: dict) -> str:
    f = res["features"]
    cls = res["class_code"]
    lbl, _ = CLASS_LABELS.get(cls, (f"Class-{cls}", "#333333"))
    return (
        f"[WIN {res['win_index']:4d} @ #{res['at_sample_idx']:6d}] "
        f"{lbl:<18} | BPM={res['bpm']:5.1f} (RR={f['f_rr']:.3f}s) | "
        f"RMS={f['f_rms']:.2f} Crest={f['f_crest']:.2f} Max={f['f_max']:.2f} "
        f"Flags=0x{res['flags']:02X}"
    )


def list_available_ports() -> str:
    try:
        from serial.tools import list_ports
        ports = list(list_ports.comports())
        if not ports:
            return "Khong tim thay cong COM nao."
        return "\n".join(f"  - {p.device}: {p.description}" for p in ports)
    except Exception:
        return "Khong the liet ke cong COM."


def run_self_test():
    dec = DualFrameDecoder()
    s1 = bytearray([SYNC1, SYNC2, TYPE_SMP, 2, 169, 0])
    s1.append(sum(s1[2:]) & 0xFF)
    s2 = bytearray([SYNC1, SYNC2, TYPE_SMP, 2, 209, 10])
    s2.append(sum(s2[2:]) & 0xFF)

    feats_q = [4096, 2048, 12288, 32, 20480, 12288, 4096, 12288, 3072, 3072, 4096, 0]
    r1 = bytearray([SYNC1, SYNC2, TYPE_RES, 28]) + struct.pack("<H", 7)
    r1.extend(struct.pack("<12h", *feats_q))
    r1.extend([2, 0])
    r1.append(sum(r1[2:]) & 0xFF)

    bad = bytearray(s1)
    bad[-1] ^= 0xFF
    stream = b"\x00\xAA\xE7\x99" + bytes(bad) + bytes(s1) + bytes(r1) + bytes(s2)

    out = []
    for pos in range(0, len(stream), 5):
        out.extend(dec.feed(stream[pos:pos + 5]))

    assert len(out) == 3
    assert out[0] == ("sample", {"raw": 169, "scaled": 0})
    assert out[1][1]["win_index"] == 7 and out[1][1]["class_code"] == 2
    assert abs(out[1][1]["features"]["f_rr"] - 0.75) < 1e-6
    assert out[2] == ("sample", {"raw": 209, "scaled": 10})
    assert dec.bad_checksums == 1 and dec.resync_drops > 0

    default_tx = Path(__file__).resolve().parent / "input_data.txt"
    if default_tx.is_file():
        tx_raw = load_hex_samples(str(default_tx))
        tx_s8 = [b - 256 if b >= 128 else b for b in tx_raw]
        assert len(tx_raw) == 768
        assert tx_raw[0] == 0xFF and tx_s8[0] == -1
        assert min(tx_s8) == -3 and max(tx_s8) == 3
        print(f"SELF-TEST TX-FILE PASS: {default_tx.name} ({len(tx_raw)} mau, s8=[{min(tx_s8)}..{max(tx_s8)}]).")

    print("SELF-TEST PASS: DualFrameDecoder + checksum + resync hoat dong chinh xac.")


def run_live(
    port: str,
    baud: int,
    save_prefix: Optional[str],
    no_plot: bool,
    window_sec: float,
    tx_file: Optional[str] = None,
    tx_rate: float = 360.0,
    tx_loop: bool = False,
):
    try:
        import serial  # noqa: F401
    except ImportError:
        raise SystemExit("Thieu pyserial. Cai dat: pip install pyserial")

    tx_bytes: Optional[bytes] = None
    if tx_file:
        tx_bytes = load_hex_samples(tx_file)
        print(
            f"[TX-UART] Nap {len(tx_bytes)} mau tu {tx_file} | "
            f"Toc do={tx_rate:.1f} Hz | Loop={'ON' if tx_loop else 'OFF'}"
        )

    plt = None
    np = None
    if not no_plot:
        try:
            import matplotlib.pyplot as plt_mod
            import numpy as np_mod
            plt = plt_mod
            np = np_mod
        except ImportError:
            print("[WARN] Khong co matplotlib/numpy -> chuyen sang che do terminal (--no-plot).")

    sample_q: Optional[queue.Queue] = None if plt is None else queue.Queue(maxsize=4096)
    result_q: queue.Queue = queue.Queue(maxsize=256)
    stats = MonitorStats()

    worker = SerialReaderWorker(
        port, baud, sample_q, result_q, stats, save_prefix,
        tx_bytes=tx_bytes, tx_rate=tx_rate, tx_loop=tx_loop,
    )
    worker.start()

    time.sleep(0.15)
    if worker.error:
        print(f"[LOI UART] Khong mo duoc {port}: {worker.error}")
        print("Cac cong COM hien co:\n" + list_available_ports())
        return

    print(f"Dang thu du lieu tu {port} @ {baud} bps... (Nhan Ctrl+C de dung)")
    if save_prefix:
        print(f"Ghi log CSV vao: {save_prefix}_samples.csv & {save_prefix}_ai_windows.csv")

    if plt is None:
        try:
            while worker.is_alive():
                try:
                    res = result_q.get(timeout=0.2)
                    print(format_result_line(res))
                except queue.Empty:
                    pass
                if worker.error:
                    print(f"[LOI UART] {worker.error}")
                    break
        except KeyboardInterrupt:
            print("\nDung thu du lieu.")
        finally:
            worker.stop()
            worker.join(timeout=1.0)
            print(
                f"Tong ket: {stats.samples_received} mau | {stats.windows_received} cua so AI | "
                f"BadChk={stats.bad_checksums} | Phan bo lop={stats.class_counts}"
            )
        return

    # --- Chế độ đồ họa thời gian thực ---
    max_pts = max(100, int(window_sec * FS_HZ))
    raw_buf = deque([0] * max_pts, maxlen=max_pts)
    scl_buf = deque([0] * max_pts, maxlen=max_pts)
    idx_buf = deque(range(-max_pts, 0), maxlen=max_pts)
    x_axis = [i / FS_HZ for i in range(max_pts)]

    # Lưu các sự kiện bất thường (sample_idx, label, color) để đánh dấu lên biểu đồ
    anomaly_events: deque = deque(maxlen=30)
    paused = False
    auto_y = False
    latest_res: Optional[dict] = None

    plt.ion()
    fig, (ax1, ax2) = plt.subplots(2, 1, figsize=(12, 7.0), sharex=True)
    fig.canvas.manager.set_window_title(f"FPGA Edge-AI ECG Monitor ({port})")

    line_scl, = ax1.plot(x_axis, list(scl_buf), color="#0284c7", linewidth=1.3, label="Scaled ECG")
    ax1.axhline(0, color="#94a3b8", linestyle="--", linewidth=0.8)
    ax1.set_title("Scaled ECG (FPGA Input)", fontsize=10.5, fontweight="bold")
    ax1.set_ylabel("Scaled ECG (s8)")
    ax1.set_ylim(-16, 16)
    ax1.grid(True, alpha=0.25)

    # Trục phụ hiển thị trạng thái AI trên biểu đồ trên
    ai_banner = ax1.text(
        0.01, 0.94, "Waiting for first 512-sample AI window...",
        transform=ax1.transAxes, fontsize=10, fontweight="bold",
        va="top", bbox=dict(boxstyle="round,pad=0.35", facecolor="#f1f5f9", edgecolor="#cbd5e1"),
    )
    anomaly_scatter = ax1.scatter([], [], color="#dc2626", s=45, zorder=5, label="Abnormal Window")
    ax1.legend(loc="upper right", fontsize=8.5)

    line_raw, = ax2.plot(
        x_axis, list(raw_buf), color="#ea580c", linewidth=1.1, label="Realtime ECG (ADC - 169)"
    )
    ax2.axhline(0, color="#94a3b8", linestyle="--", linewidth=0.9, label="Baseline (0)")
    ax2.set_title("Realtime ECG", fontsize=10.5, fontweight="bold")
    ax2.set_ylabel("Realtime ECG (ADC - 169)")
    ax2.set_xlabel("Time (s) | Phim tat: [Space] Tam dung | [A] Auto-Y | [C] Xoa dem | [S] Chup anh")
    ax2.set_ylim(-64, 64)
    ax2.grid(True, alpha=0.25)
    ax2.tick_params(labelbottom=True, labelleft=True)

    ecg_banner = ax2.text(
        0.01, 0.94, "Realtime ECG (Raw ADC - 169) | Baseline: 0",
        transform=ax2.transAxes, fontsize=9.5, fontweight="bold",
        va="top", bbox=dict(boxstyle="round,pad=0.3", facecolor="#fff7ed", edgecolor="#fdba74"),
    )
    anomaly_scatter_raw = ax2.scatter([], [], color="#dc2626", s=45, zorder=5, label="Abnormal Window")
    ax2.legend(loc="upper right", fontsize=8.5)

    telemetry_txt = fig.suptitle("", fontsize=10.5)
    plt.tight_layout(rect=[0, 0, 1, 0.94], h_pad=1.6)

    def on_key(event):
        nonlocal paused, auto_y
        if event.key == " ":
            paused = not paused
        elif event.key in ("a", "A"):
            auto_y = not auto_y
            if not auto_y:
                ax1.set_ylim(-16, 16)
                ax2.set_ylim(-64, 64)
        elif event.key in ("c", "C"):
            raw_buf.extend([0] * max_pts)
            scl_buf.extend([0] * max_pts)
            last_idx = idx_buf[-1] if idx_buf else 0
            idx_buf.extend(range(last_idx + 1, last_idx + 1 + max_pts))
            anomaly_events.clear()
            anomaly_scatter.set_offsets(np.empty((0, 2)))
            anomaly_scatter_raw.set_offsets(np.empty((0, 2)))
        elif event.key in ("s", "S"):
            snap_name = f"ecg_snapshot_{int(time.time())}.png"
            fig.savefig(snap_name, dpi=150)
            print(f"[SNAPSHOT] Da luu anh do thi: {snap_name}")

    fig.canvas.mpl_connect("key_press_event", on_key)

    try:
        while plt.fignum_exists(fig.number):
            if worker.error:
                print(f"[LOI UART] {worker.error}")
                break

            # Rút toàn bộ mẫu mới từ queue
            while True:
                try:
                    s_idx, raw_v, scl_v = sample_q.get_nowait()
                    if not paused:
                        idx_buf.append(s_idx)
                        raw_buf.append(raw_v - BASELINE_ADC)
                        scl_buf.append(scl_v)
                except queue.Empty:
                    break

            # Rút toàn bộ kết quả AI mới từ queue
            while True:
                try:
                    res = result_q.get_nowait()
                    latest_res = res
                    print(format_result_line(res))
                    if res["class_code"] != 0:
                        lbl, col = CLASS_LABELS.get(res["class_code"], ("Abnormal", "#dc2626"))
                        anomaly_events.append((res["at_sample_idx"], lbl, col))
                except queue.Empty:
                    break

            if not paused:
                line_scl.set_ydata(scl_buf)
                line_raw.set_ydata(raw_buf)
                if auto_y and scl_buf:
                    lo_y = min(scl_buf)
                    hi_y = max(scl_buf)
                    pad = max(2.0, 0.15 * max(1, hi_y - lo_y))
                    ax1.set_ylim(lo_y - pad, hi_y + pad)

                    lo_r = min(0, min(raw_buf))
                    hi_r = max(0, max(raw_buf))
                    pad_r = max(8.0, 0.15 * max(1, hi_r - lo_r))
                    ax2.set_ylim(lo_r - pad_r, hi_r + pad_r)

                # Cập nhật vị trí các điểm đánh dấu nhịp bất thường trên trục thời gian hiện tại
                if idx_buf and anomaly_events:
                    oldest_idx = idx_buf[0]
                    pts_x, pts_y, pts_y_raw = [], [], []
                    scl_list = list(scl_buf)
                    raw_list = list(raw_buf)
                    for ev_idx, _, _ in anomaly_events:
                        offset = ev_idx - oldest_idx
                        if 0 <= offset < len(scl_list):
                            pts_x.append(offset / FS_HZ)
                            pts_y.append(scl_list[offset])
                            pts_y_raw.append(raw_list[offset])
                    if pts_x:
                        anomaly_scatter.set_offsets(list(zip(pts_x, pts_y)))
                        anomaly_scatter_raw.set_offsets(list(zip(pts_x, pts_y_raw)))
                    else:
                        anomaly_scatter.set_offsets(np.empty((0, 2)))
                        anomaly_scatter_raw.set_offsets(np.empty((0, 2)))
                else:
                    anomaly_scatter.set_offsets(np.empty((0, 2)))
                    anomaly_scatter_raw.set_offsets(np.empty((0, 2)))

                if raw_buf:
                    ecg_banner.set_text(
                        f"ECG (ADC - 169): {raw_buf[-1]:+d}  |  "
                        f"Min/Max: {min(raw_buf):+d} / {max(raw_buf):+d}  |  Baseline: 0"
                    )

                if latest_res is not None:
                    f = latest_res["features"]
                    cls = latest_res["class_code"]
                    lbl, col = CLASS_LABELS.get(cls, (f"Class-{cls}", "#334155"))
                    ai_banner.set_text(
                        f"AI Prediction: {lbl}  |  BPM: {latest_res['bpm']:.1f} (RR={f['f_rr']:.3f}s)  |  "
                        f"RMS={f['f_rms']:.2f}  Crest={f['f_crest']:.2f}  Max={f['f_max']:.2f}"
                    )
                    ai_banner.get_bbox_patch().set_edgecolor(col)
                    ai_banner.set_color(col)

            state_tag = "[PAUSED]" if paused else "[LIVE]"
            tx_part = f" | TX: {stats.tx_sent}" if tx_bytes else ""
            telemetry_txt.set_text(
                f"{state_tag} Port: {port} | Fs: {stats.actual_fs_hz:5.1f} Hz{tx_part} | "
                f"Samples: {stats.samples_received} | Windows: {stats.windows_received} | "
                f"BadChk: {stats.bad_checksums} | DropBytes: {stats.resync_drops}"
            )

            fig.canvas.draw_idle()
            plt.pause(0.03)  # ~33 FPS

    except KeyboardInterrupt:
        print("\nDung thu du lieu.")
    finally:
        worker.stop()
        worker.join(timeout=1.0)
        print(
            f"Tong ket: {stats.samples_received} mau | {stats.windows_received} cua so AI | "
            f"BadChk={stats.bad_checksums} | Phan bo lop={stats.class_counts}"
        )


def main():
    p = argparse.ArgumentParser(description="Pro Live ECG UART Monitor (360Hz waveform + FPGA AI)")
    p.add_argument("--port", default="COM5", help="Cong COM UART (mac dinh COM6)")
    p.add_argument("--baud", type=int, default=115200, help="Toc do baud (mac dinh 115200)")
    p.add_argument("--window-sec", type=float, default=5.0, help="Do rong cua so ve (giay)")
    p.add_argument("--save-prefix", default=None, help="Tien to file CSV (xuat _samples.csv va _ai_windows.csv)")
    p.add_argument("--tx-file", default=None, help="Gui du lieu gia hex qua UART RX (vd: input_data.txt)")
    p.add_argument("--tx-rate", type=float, default=360.0, help="Toc do gui mau gia qua UART RX (Hz, mac dinh 360)")
    p.add_argument("--tx-loop", action="store_true", help="Lap vo han file --tx-file qua UART RX")
    p.add_argument("--no-plot", action="store_true", help="Chi in ket qua ra terminal")
    p.add_argument("--self-test", action="store_true", help="Chay kiem tra bo giai ma offline")
    args = p.parse_args()

    if args.self_test:
        run_self_test()
    else:
        run_live(
            args.port, args.baud, args.save_prefix, args.no_plot, args.window_sec,
            tx_file=args.tx_file, tx_rate=args.tx_rate, tx_loop=args.tx_loop,
        )


if __name__ == "__main__":
    main()