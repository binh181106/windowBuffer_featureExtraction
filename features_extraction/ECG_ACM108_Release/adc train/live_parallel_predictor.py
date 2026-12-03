#!/usr/bin/env python3
"""Parallel Live ECG Analyzer & Expected Classifier for `adc train`.

Runs concurrently alongside `pc_ecg_monitor_v2.py` while connected to the FPGA:
  - Tails `<prefix>_samples.csv` (and `<prefix>_ai_windows.csv` if present)
    without opening or conflicting with the COM port.
  - Reproduces the `create_dataset_adc.py` preprocessing + 12-feature
    extraction pipeline (512-sample windows, stride 256 @ 360 Hz).
  - Runs BOTH:
      1) PyTorch Float32 MLP (`mlp_fpga_best.pth` + `scaler_params_fpga.csv`)
      2) Bit-exact Q4.12 Fixed-Point MLP (`weight.hex`, mirroring `hr_top.v`)
  - Compares Python expected predictions against FPGA hardware output in real time.

Usage (Terminal 1 - FPGA UART logger/plotter):
  python pc_ecg_monitor_v2.py --port COM6 --save-prefix ecg_live

Usage (Terminal 2 - Parallel Python Expected Predictor):
  cd "adc train"
  python live_parallel_predictor.py --prefix ..\\ecg_live
  python live_parallel_predictor.py --self-test
"""
import argparse
import csv
import math
import shutil
import tempfile
import threading
import time
from collections import deque
from pathlib import Path
from typing import Dict, List, Optional, Tuple

import numpy as np
import pandas as pd

SCRIPT_DIR = Path(__file__).resolve().parent
DEFAULT_MODEL_PATH = SCRIPT_DIR / "mlp_fpga_best.pth"
DEFAULT_SCALER_PATH = SCRIPT_DIR / "scaler_params_fpga.csv"
DEFAULT_HEX_PATH = SCRIPT_DIR / "weight.hex"

FS_HZ = 360.0
WINDOW_SAMPLES = 512
STRIDE_SAMPLES = 256
HALF_WINDOW = WINDOW_SAMPLES // 2
REFRACTORY_MIN_SAMPLES = int(0.20 * FS_HZ)  # 72 samples (0.20s)
RR_MIN_SEC = 0.20
RR_MAX_SEC = 3.00

FEATURE_NAMES = [
    "f_rms", "f_var", "f_peak", "f_zc", "f_ptp", "f_crest",
    "f_half_ratio", "f_max", "f_rr", "f_rr_prev", "f_rr_ratio", "f_rr_diff",
]

# Class labels matching train.py & create_dataset_adc.py
CLASS_NAMES: Dict[int, str] = {
    0: "Normal (0)",
    1: "Fast/Tachy (1)",
    2: "Slow/Brady (2)",
    3: "Abnormal (3)",
}


def sat32(val: int) -> int:
    if val > 2147483647:
        return 2147483647
    if val < -2147483648:
        return -2147483648
    return val


def to_q412_s16(val: float) -> int:
    q = int(round(val * 4096.0))
    if q > 32767:
        return 32767
    if q < -32768:
        return -32768
    return q


class Float32Predictor:
    """Exact PyTorch float32 inference using scaler_params_fpga.csv + mlp_fpga_best.pth."""

    def __init__(self, model_path: Path, scaler_path: Path):
        self.available = False
        self.error: Optional[str] = None
        self.mean = np.zeros(12, dtype=np.float64)
        self.scale = np.ones(12, dtype=np.float64)
        self.model = None
        self._torch = None

        if not scaler_path.is_file():
            self.error = f"Missing {scaler_path.name}"
            return
        df_sc = pd.read_csv(scaler_path)
        self.mean = df_sc["mean"].to_numpy(dtype=np.float64)[:12]
        self.scale = df_sc["scale"].to_numpy(dtype=np.float64)[:12]

        if not model_path.is_file():
            self.error = f"Missing {model_path.name}"
            return

        try:
            import torch
            import torch.nn as nn
        except ImportError as exc:
            self.error = f"PyTorch unavailable ({exc})"
            return

        class HeartRateNet(nn.Module):
            def __init__(self):
                super().__init__()
                self.fc1 = nn.Linear(12, 8)
                self.relu = nn.ReLU()
                self.fc2 = nn.Linear(8, 4)

            def forward(self, x):
                return self.fc2(self.relu(self.fc1(x)))

        model = HeartRateNet()
        try:
            state = torch.load(model_path, map_location="cpu", weights_only=True)
        except TypeError:
            state = torch.load(model_path, map_location="cpu")
        model.load_state_dict(state)
        model.eval()

        self._torch = torch
        self.model = model
        self.available = True

    def predict(self, features: List[float]) -> Optional[Tuple[int, np.ndarray, np.ndarray]]:
        if not self.available:
            return None
        x = np.asarray(features, dtype=np.float64)
        x_norm = (x - self.mean) / (self.scale + 1e-12)
        t = self._torch.tensor(x_norm, dtype=self._torch.float32).unsqueeze(0)
        with self._torch.no_grad():
            logits = self.model(t).squeeze(0)
            probs = self._torch.softmax(logits, dim=0).numpy()
            logits_np = logits.numpy()
        cls = int(np.argmax(logits_np))
        return cls, probs, logits_np


class Q412Predictor:
    """Bit-exact Q4.12 fixed-point MLP mirroring hr_top.v using weight.hex."""

    def __init__(self, hex_path: Path):
        if not hex_path.is_file():
            raise FileNotFoundError(f"Missing {hex_path}")
        words: List[int] = []
        for raw_line in hex_path.read_text(encoding="utf-8").splitlines():
            s = raw_line.strip()
            if not s or s.startswith("#"):
                continue
            v = int(s, 16)
            if v >= 0x8000:
                v -= 0x10000
            words.append(v)
        if len(words) != 164:
            raise ValueError(f"Expected 164 words in {hex_path}, got {len(words)}")

        self.mean = words[0:12]
        self.inv_scale = words[12:24]
        self.fc1_w = words[24:120]
        self.fc1_b = words[120:128]
        self.fc2_w = words[128:160]
        self.fc2_b = words[160:164]

    def predict(self, features: List[float]) -> Tuple[int, List[int]]:
        fq = [to_q412_s16(v) for v in features]
        norm = [sat32(((fq[i] - self.mean[i]) * self.inv_scale[i]) >> 12) for i in range(12)]

        fc1_out = [0] * 8
        for n in range(8):
            acc = 0
            base = n * 12
            for k in range(12):
                acc = sat32(acc + ((norm[k] * self.fc1_w[base + k]) >> 12))
            acc = sat32(acc + self.fc1_b[n])
            fc1_out[n] = acc if acc > 0 else 0

        fc2_out = [0] * 4
        for n in range(4):
            acc = 0
            base = n * 8
            for k in range(8):
                acc = sat32(acc + ((fc1_out[k] * self.fc2_w[base + k]) >> 12))
            fc2_out[n] = sat32(acc + self.fc2_b[n])

        if fc2_out[0] >= fc2_out[1] and fc2_out[0] >= fc2_out[2] and fc2_out[0] >= fc2_out[3]:
            cls = 0
        elif fc2_out[1] >= fc2_out[2] and fc2_out[1] >= fc2_out[3]:
            cls = 1
        elif fc2_out[2] >= fc2_out[3]:
            cls = 2
        else:
            cls = 3
        return cls, fc2_out


def extract_12_features(signal_window: np.ndarray, rr_curr: float, rr_prev: float) -> List[float]:
    """Exact mirror of create_dataset_adc.py's extract_12_features()."""
    n = len(signal_window)
    half = n // 2
    w = signal_window.astype(np.float64)

    rms_val = float(np.sqrt(np.mean(w ** 2)))
    peak_val = float(np.max(np.abs(w)))
    max_val = float(np.max(w))
    min_val = float(np.min(w))

    f_rms = rms_val
    f_var = float(np.var(w))
    f_peak = peak_val
    f_zc = float(np.sum(np.diff(np.sign(w)) != 0) / n)
    f_ptp = float(max_val - min_val)
    f_crest = float(np.clip(peak_val / (rms_val + 1e-9), 0.0, 15.0))

    rms_h1 = float(np.sqrt(np.mean(w[:half] ** 2)))
    rms_h2 = float(np.sqrt(np.mean(w[half:] ** 2)))
    f_half_ratio = float(rms_h1 / (rms_h2 + 1e-9))
    f_max = max_val

    f_rr = float(rr_curr)
    f_rr_prev = float(rr_prev)
    f_rr_ratio = float(rr_curr / (rr_prev + 1e-9)) if rr_prev > 0.0 else (1.0 if rr_curr == 0.0 else 1.0)
    f_rr_diff = float(rr_curr - rr_prev)

    return [
        f_rms, f_var, f_peak, f_zc, f_ptp, f_crest,
        f_half_ratio, f_max,
        f_rr, f_rr_prev, f_rr_ratio, f_rr_diff,
    ]


class RPeakTracker:
    """Continuous R-peak & RR-interval tracker across sliding 360 Hz windows."""

    def __init__(self, threshold_mode: str = "auto"):
        self.threshold_mode = threshold_mode
        self.fixed_thresh = None if threshold_mode == "auto" else float(threshold_mode)
        self.last_peak_idx: Optional[int] = None
        self.rr_curr: float = 0.0
        self.rr_prev: float = 0.0

    def compute_threshold(self, win_sig: np.ndarray) -> float:
        if self.fixed_thresh is not None:
            return self.fixed_thresh
        pos = win_sig[win_sig > 0]
        if len(pos) == 0:
            return 2.0
        p98 = float(np.percentile(pos, 98))
        return max(2.0, 0.45 * p98)

    def scan_new_samples(
        self,
        full_history: List[float],
        scan_start: int,
        scan_end: int,
        thresh: float,
    ) -> int:
        peaks_found = 0
        # Local maximum at k-1 requires k in [max(2, scan_start), scan_end)
        lo = max(2, scan_start)
        for k in range(lo, scan_end):
            s_prev2 = full_history[k - 2]
            s_prev1 = full_history[k - 1]
            s_curr = full_history[k]
            if s_prev1 > thresh and s_prev1 >= s_prev2 and s_prev1 > s_curr:
                peak_idx = k - 1
                if self.last_peak_idx is None:
                    self.last_peak_idx = peak_idx
                    peaks_found += 1
                else:
                    diff_samples = peak_idx - self.last_peak_idx
                    if diff_samples >= REFRACTORY_MIN_SAMPLES:
                        rr_sec = diff_samples / FS_HZ
                        self.last_peak_idx = peak_idx
                        peaks_found += 1
                        if RR_MIN_SEC <= rr_sec <= RR_MAX_SEC:
                            self.rr_prev = self.rr_curr if self.rr_curr > 0.0 else rr_sec
                            self.rr_curr = rr_sec
        return peaks_found


class CsvTailer:
    """Partial-line-safe incremental CSV tailer for files written concurrently."""

    def __init__(self, path: Path):
        self.path = path
        self.offset = 0
        self.partial = ""
        self.header: Optional[List[str]] = None

    def poll_rows(self) -> List[Dict[str, str]]:
        if not self.path.is_file():
            return []
        size = self.path.stat().st_size
        if size < self.offset:
            # File truncated / restarted by pc_ecg_monitor_v2
            self.offset = 0
            self.partial = ""
            self.header = None
        if size == self.offset:
            return []

        with self.path.open("r", encoding="utf-8", errors="replace") as fh:
            fh.seek(self.offset)
            chunk = fh.read()
            self.offset = fh.tell()

        if not chunk:
            return []

        data = self.partial + chunk
        lines = data.splitlines(keepends=True)
        complete_lines: List[str] = []
        if lines and not lines[-1].endswith(("\n", "\r")):
            self.partial = lines[-1]
            complete_lines = lines[:-1]
        else:
            self.partial = ""
            complete_lines = lines

        rows: List[Dict[str, str]] = []
        for raw_ln in complete_lines:
            ln = raw_ln.strip()
            if not ln:
                continue
            parsed = next(csv.reader([ln]))
            if self.header is None:
                self.header = parsed
                continue
            if len(parsed) != len(self.header):
                continue
            rows.append(dict(zip(self.header, parsed)))
        return rows


class ParallelEcgAnalyzer:
    """Processes incoming sample & FPGA-window CSV rows in lockstep."""

    def __init__(
        self,
        samples_csv: Path,
        windows_csv: Optional[Path],
        float_pred: Float32Predictor,
        q412_pred: Q412Predictor,
        source_mode: str = "raw",
        baseline: float = 169.0,
        use_iir: bool = True,
        threshold_mode: str = "auto",
        out_csv: Optional[Path] = None,
    ):
        self.samples_tailer = CsvTailer(samples_csv)
        self.windows_tailer = CsvTailer(windows_csv) if windows_csv else None
        self.float_pred = float_pred
        self.q412_pred = q412_pred
        self.source_mode = source_mode
        self.baseline = baseline
        self.use_iir = use_iir
        self.tracker = RPeakTracker(threshold_mode=threshold_mode)

        self.raw_history: List[int] = []
        self.proc_history: List[float] = []
        self.iir_y: Optional[float] = None
        self.next_win_end = WINDOW_SAMPLES
        self.win_index = 0

        self.py_windows: Dict[int, dict] = {}
        self.fpga_windows: Dict[int, dict] = {}
        self.reported_pairs = set()

        self.out_file = None
        self.out_writer = None
        if out_csv is not None:
            out_csv.parent.mkdir(parents=True, exist_ok=True)
            self.out_file = out_csv.open("w", newline="", encoding="utf-8")
            self.out_writer = csv.writer(self.out_file)
            self.out_writer.writerow([
                "win_index", "at_sample", "raw_min", "raw_mean", "raw_max",
                "thresh", "bpm", "py_f32_class", "py_f32_conf", "py_q412_class",
                "fpga_class", "fpga_q412_on_fpga_feats", *FEATURE_NAMES,
            ])

    def close(self):
        if self.out_file is not None:
            self.out_file.close()
            self.out_file = None

    def _ingest_sample(self, raw_v: int, scl_v: int):
        self.raw_history.append(raw_v)
        if self.source_mode == "scaled":
            x_val = float(scl_v)
        else:
            x_val = float(raw_v) - self.baseline

        if self.use_iir:
            if self.iir_y is None:
                self.iir_y = x_val
            else:
                self.iir_y = self.iir_y + (x_val - self.iir_y) / 8.0
            self.proc_history.append(self.iir_y)
        else:
            self.proc_history.append(x_val)

    def step(self) -> List[dict]:
        # 1. Read any new sample rows
        for row in self.samples_tailer.poll_rows():
            try:
                raw_v = int(float(row["raw_adc"]))
                scl_v = int(float(row["scaled_ecg"]))
            except (KeyError, ValueError):
                continue
            self._ingest_sample(raw_v, scl_v)

        # 2. Read any new FPGA AI window rows
        if self.windows_tailer is not None:
            for row in self.windows_tailer.poll_rows():
                try:
                    widx = int(row["win_index"])
                    cls = int(row["class_code"])
                    fpga_feats = [float(row[k]) for k in FEATURE_NAMES]
                except (KeyError, ValueError):
                    continue
                q_on_fpga, _ = self.q412_pred.predict(fpga_feats)
                self.fpga_windows[widx] = {
                    "win_index": widx,
                    "class_code": cls,
                    "bpm": float(row.get("bpm", 0.0)),
                    "flags": row.get("flags", "0x00"),
                    "features": fpga_feats,
                    "q412_on_fpga_feats": q_on_fpga,
                }

        # 3. Process every newly completed 512-sample window (stride 256)
        new_results: List[dict] = []
        while len(self.proc_history) >= self.next_win_end:
            w_end = self.next_win_end
            w_start = w_end - WINDOW_SAMPLES
            self.win_index += 1

            win_proc = np.asarray(self.proc_history[w_start:w_end], dtype=np.float64)
            win_raw = np.asarray(self.raw_history[w_start:w_end], dtype=np.int32)

            thresh = self.tracker.compute_threshold(win_proc)
            scan_start = 0 if self.win_index == 1 else (w_end - STRIDE_SAMPLES)
            self.tracker.scan_new_samples(self.proc_history, scan_start, w_end, thresh)

            feats = extract_12_features(win_proc, self.tracker.rr_curr, self.tracker.rr_prev)
            bpm = (60.0 / self.tracker.rr_curr) if self.tracker.rr_curr > 0.2 else 0.0

            f32_out = self.float_pred.predict(feats)
            if f32_out is not None:
                f32_cls, f32_probs, _ = f32_out
                f32_conf = float(f32_probs[f32_cls] * 100.0)
            else:
                f32_cls, f32_conf = None, 0.0

            q412_cls, _ = self.q412_pred.predict(feats)

            rec = {
                "win_index": self.win_index,
                "at_sample": w_end,
                "raw_min": int(np.min(win_raw)),
                "raw_mean": float(np.mean(win_raw)),
                "raw_max": int(np.max(win_raw)),
                "thresh": thresh,
                "bpm": bpm,
                "rr_curr": self.tracker.rr_curr,
                "features": feats,
                "py_f32_class": f32_cls,
                "py_f32_conf": f32_conf,
                "py_q412_class": q412_cls,
            }
            self.py_windows[self.win_index] = rec
            new_results.append(rec)
            self.next_win_end += STRIDE_SAMPLES

        # 4. Print new windows (and FPGA comparison when matched)
        for widx in sorted(self.py_windows.keys()):
            if widx in self.reported_pairs:
                continue
            rec = self.py_windows[widx]
            fpga = self.fpga_windows.get(widx)
            # Wait briefly only if windows_tailer exists and has no newer windows yet
            if self.windows_tailer is not None and fpga is None:
                if max(self.fpga_windows.keys(), default=0) < widx:
                    # Wait until either FPGA row arrives or next Python window completes
                    if (self.win_index - widx) < 1:
                        continue
            self.reported_pairs.add(widx)
            self._emit_record(rec, fpga)

        return new_results

    def flush_pending(self):
        for widx in sorted(self.py_windows.keys()):
            if widx not in self.reported_pairs:
                self.reported_pairs.add(widx)
                self._emit_record(self.py_windows[widx], self.fpga_windows.get(widx))

    def _emit_record(self, rec: dict, fpga: Optional[dict]):
        f32_cls = rec["py_f32_class"]
        q412_cls = rec["py_q412_class"]
        f32_str = (
            f"{CLASS_NAMES[f32_cls]} ({rec['py_f32_conf']:4.1f}%)"
            if f32_cls is not None else "N/A"
        )
        q412_str = CLASS_NAMES[q412_cls]

        if fpga is not None:
            fpga_str = CLASS_NAMES.get(fpga["class_code"], str(fpga["class_code"]))
            match_f32 = "MATCH" if f32_cls == fpga["class_code"] else "DIFF"
            cmp_part = (
                f" | FPGA={fpga_str} [{match_f32}]"
                f" (Q4.12@FPGA_feats={fpga['q412_on_fpga_feats']})"
            )
            fpga_cls_val = fpga["class_code"]
            fpga_q_val = fpga["q412_on_fpga_feats"]
        else:
            cmp_part = ""
            fpga_cls_val = ""
            fpga_q_val = ""

        print(
            f"[WIN {rec['win_index']:4d} @ #{rec['at_sample']:6d}] "
            f"PyF32={f32_str} | PyQ4.12={q412_str} | "
            f"BPM={rec['bpm']:5.1f} | ADC=[{rec['raw_min']}..{rec['raw_mean']:.1f}..{rec['raw_max']}]"
            f"{cmp_part}"
        )

        if self.out_writer is not None:
            self.out_writer.writerow([
                rec["win_index"],
                rec["at_sample"],
                rec["raw_min"],
                f"{rec['raw_mean']:.2f}",
                rec["raw_max"],
                f"{rec['thresh']:.3f}",
                f"{rec['bpm']:.2f}",
                "" if f32_cls is None else f32_cls,
                f"{rec['py_f32_conf']:.2f}",
                q412_cls,
                fpga_cls_val,
                fpga_q_val,
                *[f"{v:.6f}" for v in rec["features"]],
            ])
            self.out_file.flush()


def find_latest_samples_csv() -> Optional[Path]:
    search_dirs = [SCRIPT_DIR.parent, Path.cwd(), SCRIPT_DIR]
    candidates: List[Path] = []
    for d in search_dirs:
        if d.is_dir():
            candidates.extend(d.glob("*_samples.csv"))
    if not candidates:
        return None
    return max(candidates, key=lambda p: p.stat().st_mtime)


def resolve_csv_paths(prefix: Optional[str], samples_csv: Optional[str], windows_csv: Optional[str]) -> Tuple[Path, Optional[Path]]:
    if samples_csv:
        s_path = Path(samples_csv)
        w_path = Path(windows_csv) if windows_csv else None
        if w_path is None and s_path.name.endswith("_samples.csv"):
            guess = s_path.with_name(s_path.name.replace("_samples.csv", "_ai_windows.csv"))
            w_path = guess
        return s_path, w_path

    if prefix:
        base = Path(prefix)
        s_path = base.with_name(f"{base.name}_samples.csv")
        w_path = Path(windows_csv) if windows_csv else base.with_name(f"{base.name}_ai_windows.csv")
        return s_path, w_path

    found = find_latest_samples_csv()
    if found is not None:
        w_guess = found.with_name(found.name.replace("_samples.csv", "_ai_windows.csv"))
        return found, w_guess

    # Fallback default matching README example in parent folder
    default_base = SCRIPT_DIR.parent / "ecg_capture"
    return (
        default_base.with_name("ecg_capture_samples.csv"),
        default_base.with_name("ecg_capture_ai_windows.csv"),
    )


def run_self_test():
    f32 = Float32Predictor(DEFAULT_MODEL_PATH, DEFAULT_SCALER_PATH)
    q412 = Q412Predictor(DEFAULT_HEX_PATH)

    # 1. Verify Q412 matches Float32 on mean vector and synthetic feature check
    mean_feats = f32.mean.tolist()
    q_cls, q_logits = q412.predict(mean_feats)
    f32_out = f32.predict(mean_feats)
    if f32_out is not None:
        f32_cls, _, _ = f32_out
        assert f32_cls == q_cls, f"Mean vector mismatch: F32={f32_cls} vs Q412={q_cls}"

    # 2. Simulate concurrent pc_ecg_monitor_v2.py writing partial chunks
    tmpdir = Path(tempfile.mkdtemp(prefix="ecg_parallel_test_"))
    try:
        smp_csv = tmpdir / "live_samples.csv"
        win_csv = tmpdir / "live_ai_windows.csv"

        # Generate 1024 samples of 75 BPM ECG-like signal (~288 samples/beat, peak ~ +60 raw -> ~15 after IIR)
        total = 1024
        raw_vals = []
        for i in range(total):
            phase = i % 288
            if phase == 100:
                v = 169 + 55
            elif phase in (99, 101):
                v = 169 + 35
            elif phase in (98, 102):
                v = 169 + 12
            elif phase == 104:
                v = 169 - 15
            else:
                v = 169 + int(round(2.0 * math.sin(2.0 * math.pi * i / 36.0)))
            raw_vals.append(v)

        writer_done = threading.Event()

        def mock_fpga_logger():
            with smp_csv.open("w", encoding="utf-8") as fs, win_csv.open("w", encoding="utf-8") as fw:
                fs.write("elapsed_s,sample_idx,raw_adc,scaled_ecg\n")
                fw.write(
                    "elapsed_s,win_index,at_sample_idx,class_code,class_label,bpm,flags,"
                    + ",".join(FEATURE_NAMES) + "\n"
                )
                fs.flush()
                fw.flush()

                w_idx = 0
                for idx, rv in enumerate(raw_vals):
                    scl = (rv - 169) >> 2
                    line = f"{idx/360.0:.4f},{idx},{rv},{scl}\n"
                    # Write partial line intentionally in the middle to test partial-line safety
                    if idx % 100 == 50:
                        half = len(line) // 2
                        fs.write(line[:half])
                        fs.flush()
                        time.sleep(0.01)
                        fs.write(line[half:])
                    else:
                        fs.write(line)
                    if idx % 64 == 63:
                        fs.flush()
                        time.sleep(0.005)

                    if (idx + 1) >= WINDOW_SAMPLES and ((idx + 1) - WINDOW_SAMPLES) % STRIDE_SAMPLES == 0:
                        w_idx += 1
                        # Write a matching FPGA window row using mean_feats so Q412@FPGA_feats == q_cls
                        fw.write(
                            f"{idx/360.0:.4f},{w_idx},{idx+1},{q_cls},{CLASS_NAMES[q_cls]},75.00,0x00,"
                            + ",".join(f"{v:.6f}" for v in mean_feats) + "\n"
                        )
                        fw.flush()
                fs.flush()
                fw.flush()
            writer_done.set()

        t = threading.Thread(target=mock_fpga_logger, daemon=True)
        t.start()

        out_csv = tmpdir / "expected_out.csv"
        analyzer = ParallelEcgAnalyzer(
            samples_csv=smp_csv,
            windows_csv=win_csv,
            float_pred=f32,
            q412_pred=q412,
            source_mode="raw",
            baseline=169.0,
            use_iir=True,
            threshold_mode="auto",
            out_csv=out_csv,
        )
        try:
            while not writer_done.is_set():
                analyzer.step()
                time.sleep(0.01)
            analyzer.step()
            analyzer.flush_pending()
        finally:
            analyzer.close()
        t.join(timeout=2.0)

        assert len(analyzer.raw_history) == total, f"Expected {total} samples, got {len(analyzer.raw_history)}"
        assert len(analyzer.py_windows) == 3, f"Expected 3 windows, got {len(analyzer.py_windows)}"
        assert len(analyzer.fpga_windows) == 3, f"Expected 3 FPGA windows, got {len(analyzer.fpga_windows)}"
        for w in (1, 2, 3):
            assert analyzer.fpga_windows[w]["q412_on_fpga_feats"] == q_cls
        assert analyzer.py_windows[3]["bpm"] > 60.0, f"Expected valid BPM on win 3, got {analyzer.py_windows[3]['bpm']}"
        assert out_csv.is_file() and len(out_csv.read_text(encoding="utf-8").splitlines()) == 4

        print(
            f"SELF-TEST PASS: tailed {total} samples (with partial lines) & 3 windows | "
            f"Float32={'ON' if f32.available else 'OFF'} | Q4.12=ON | Win3 BPM={analyzer.py_windows[3]['bpm']:.1f}"
        )
    finally:
        shutil.rmtree(tmpdir, ignore_errors=True)


def main():
    p = argparse.ArgumentParser(
        description="Parallel Python Expected ECG Predictor (runs alongside pc_ecg_monitor_v2.py)"
    )
    p.add_argument("--prefix", default=None, help="Trung --save-prefix cua pc_ecg_monitor_v2.py (vd: ..\\ecg_capture)")
    p.add_argument("--samples-csv", default=None, help="Duong dan file *_samples.csv")
    p.add_argument("--windows-csv", default=None, help="Duong dan file *_ai_windows.csv (de so sanh FPGA)")
    p.add_argument("--source", choices=["raw", "scaled"], default="raw", help="Lay cot raw_adc (mac dinh) hay scaled_ecg")
    p.add_argument("--baseline", type=float, default=169.0, help="Gia tri baseline ADC tru di (mac dinh 169)")
    p.add_argument("--no-iir", action="store_true", help="Tat bo loc IIR (>>3) trong create_dataset_adc.py")
    p.add_argument("--threshold", default="auto", help="Nguong bat dinh R ('auto' hoac so thuc, vd: 3.0)")
    p.add_argument("--poll", type=float, default=0.25, help="Chu ky quet file moi (giay, mac dinh 0.25)")
    p.add_argument("--once", action="store_true", help="Tinh het du lieu hien co roi thoat (khong cho them)")
    p.add_argument("--out", default=None, help="Luu ket qua du kien ra file CSV")
    p.add_argument("--self-test", action="store_true", help="Chay kiem tra noi bo khong can board")
    args = p.parse_args()

    if args.self_test:
        run_self_test()
        return

    f32 = Float32Predictor(DEFAULT_MODEL_PATH, DEFAULT_SCALER_PATH)
    q412 = Q412Predictor(DEFAULT_HEX_PATH)

    smp_path, win_path = resolve_csv_paths(args.prefix, args.samples_csv, args.windows_csv)
    out_path = Path(args.out) if args.out else None

    print("=" * 72)
    print("PARALLEL PYTHON ECG PREDICTOR (adc train)")
    print(f"  Samples CSV : {smp_path}")
    print(f"  Windows CSV : {win_path if win_path else 'None'}")
    print(f"  PyTorch F32 : {'READY (mlp_fpga_best.pth)' if f32.available else f32.error}")
    print("  Q4.12 Fixed : READY (weight.hex)")
    print(f"  Preprocess  : source={args.source}, baseline={args.baseline}, iir={not args.no_iir}, thresh={args.threshold}")
    print("  (Nhan Ctrl+C de dung)")
    print("=" * 72)

    analyzer = ParallelEcgAnalyzer(
        samples_csv=smp_path,
        windows_csv=win_path,
        float_pred=f32,
        q412_pred=q412,
        source_mode=args.source,
        baseline=args.baseline,
        use_iir=not args.no_iir,
        threshold_mode=args.threshold,
        out_csv=out_path,
    )

    waited_msg = False
    try:
        while True:
            if not smp_path.is_file() and not waited_msg:
                print(f"[CHO FILE] Dang cho {smp_path.name} duoc tao boi pc_ecg_monitor_v2.py...")
                waited_msg = True
            analyzer.step()
            if args.once:
                analyzer.flush_pending()
                break
            time.sleep(args.poll)
    except KeyboardInterrupt:
        print("\nDung phan tich song song.")
        analyzer.flush_pending()
    finally:
        analyzer.close()
        total_w = len(analyzer.py_windows)
        matched = sum(
            1 for w, r in analyzer.py_windows.items()
            if w in analyzer.fpga_windows and r["py_f32_class"] == analyzer.fpga_windows[w]["class_code"]
        )
        compared = sum(1 for w in analyzer.py_windows if w in analyzer.fpga_windows)
        print(
            f"Tong ket: {len(analyzer.raw_history)} mau | {total_w} cua so Python | "
            f"So khop FPGA={matched}/{compared}"
        )


if __name__ == "__main__":
    main()
