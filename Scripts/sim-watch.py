#!/usr/bin/env python3
"""cantrip sim watch — 60fps iOS Simulator video recording, anomaly analysis & contact-sheet generator.

Never calls `simctl create/clone/delete/erase`. Operates strictly on a leased pool simulator UDID.

Usage:
  sim-watch.py run --udid <UDID> --out <dir> [--fps 60] [--display <name>] [--max-seconds 180] [--json] [--fail-on-anomaly] -- <cmd...>
  sim-watch.py --udid <UDID> --out <dir> [options] -- <cmd...>
  sim-watch.py start --udid <UDID> --out <dir> [--fps 60] [--display <name>] [--max-seconds 180] [--json]
  sim-watch.py stop --out <dir> [--fps 60] [--json] [--fail-on-anomaly]
  sim-watch.py analyze [--video <path.mp4>] --out <dir> [--fps 60] [--json] [--fail-on-anomaly]
"""
from __future__ import annotations

import argparse
import json
import math
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from collections import deque
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Any, Sequence

try:
    import numpy as np
except ImportError:  # pragma: no cover
    np = None  # type: ignore[assignment]

try:
    from PIL import Image, ImageDraw, ImageFont
except ImportError:  # pragma: no cover
    Image = None  # type: ignore[assignment]
    ImageDraw = None  # type: ignore[assignment]
    ImageFont = None  # type: ignore[assignment]

REPORT_SCHEMA_VERSION = 1
DEFAULT_FPS = 60
DEFAULT_MAX_SECONDS = 180
ANALYSIS_WIDTH = 180
STATE_FILENAME = "watch-state.json"
VIDEO_FILENAME = "recording.mp4"
REPORT_FILENAME = "report.json"
SHEET_FILENAME = "contact-sheet.png"


class SimWatchError(RuntimeError):
    pass


def find_tool(name: str, extra_paths: Sequence[str] = ()) -> str:
    found = shutil.which(name)
    if found:
        return found
    for candidate in extra_paths:
        if os.path.isfile(candidate) and os.access(candidate, os.X_OK):
            return candidate
    raise SimWatchError(f"Required tool `{name}` not found in PATH or standard locations.")


def find_ffmpeg() -> str:
    return find_tool("ffmpeg", ("/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"))


def find_ffprobe() -> str:
    return find_tool("ffprobe", ("/opt/homebrew/bin/ffprobe", "/usr/local/bin/ffprobe"))


def probe_video(video_path: Path) -> dict[str, Any]:
    ffprobe = find_ffprobe()
    proc = subprocess.run(
        [
            ffprobe,
            "-v",
            "error",
            "-select_streams",
            "v:0",
            "-show_entries",
            "stream=width,height,avg_frame_rate,r_frame_rate,nb_frames,duration:format=duration",
            "-of",
            "json",
            str(video_path),
        ],
        capture_output=True,
        text=True,
        timeout=30,
    )
    if proc.returncode != 0:
        raise SimWatchError(f"ffprobe failed on {video_path}: {proc.stderr.strip()}")
    data = json.loads(proc.stdout or "{}")
    streams = data.get("streams") or []
    stream = streams[0] if streams else {}
    width = int(stream.get("width") or 0)
    height = int(stream.get("height") or 0)
    duration = float(
        stream.get("duration")
        or (data.get("format") or {}).get("duration")
        or 0.0
    )

    def _parse_rate(raw: str | None) -> float:
        if not raw or raw in ("0/0", "N/A"):
            return 0.0
        if "/" in raw:
            num, den = raw.split("/", 1)
            try:
                d = float(den)
                return float(num) / d if d > 0 else 0.0
            except ValueError:
                return 0.0
        try:
            return float(raw)
        except ValueError:
            return 0.0

    src_fps = _parse_rate(stream.get("avg_frame_rate")) or _parse_rate(stream.get("r_frame_rate")) or 60.0
    if width <= 0 or height <= 0:
        raise SimWatchError(f"Invalid video dimensions ({width}x{height}) in {video_path}")
    return {
        "width": width,
        "height": height,
        "duration_seconds": round(duration, 4),
        "source_fps": round(src_fps, 2),
    }


def _vertical_signature(crop: "np.ndarray") -> "np.ndarray":
    """1D vertical profile combining row luminance and horizontal edge energy."""
    row_mean = crop.mean(axis=1)
    if crop.shape[1] > 1:
        edge = np.abs(crop[:, 1:] - crop[:, :-1]).mean(axis=1)
    else:
        edge = np.zeros_like(row_mean)
    sig = (row_mean - row_mean.mean()) + 1.8 * (edge - edge.mean())
    norm = float(np.linalg.norm(sig))
    if norm < 1e-4:
        return np.zeros_like(sig)
    return sig / norm


def _estimate_vertical_shift(
    prev_sig: "np.ndarray",
    curr_sig: "np.ndarray",
    max_lag: int,
) -> tuple[int, float]:
    """Returns (dy_px, correlation) where dy > 0 means content moved downward and dy < 0 upward."""
    length = prev_sig.shape[0]
    if length < 16:
        return 0, 0.0
    if float(np.linalg.norm(prev_sig)) < 0.1 or float(np.linalg.norm(curr_sig)) < 0.1:
        return 0, 0.0

    zero_corr = float(np.dot(prev_sig, curr_sig))
    best_lag = 0
    best_corr = zero_corr
    limit = min(max_lag, length // 2)
    for lag in range(-limit, limit + 1):
        if lag == 0:
            continue
        if lag > 0:
            a = prev_sig[: length - lag]
            b = curr_sig[lag:]
        else:
            k = -lag
            a = prev_sig[k:]
            b = curr_sig[: length - k]
        denom = float(np.linalg.norm(a) * np.linalg.norm(b))
        if denom < 1e-5:
            continue
        corr = float(np.dot(a, b)) / denom
        if corr > best_corr:
            best_corr = corr
            best_lag = lag
    # Require clear peak above zero-lag so static or low-contrast frames don't report noise shifts.
    if best_lag != 0 and (best_corr < 0.78 or (best_corr - zero_corr) < 0.03):
        return 0, zero_corr
    return best_lag, best_corr


def analyze_video(
    video_path: Path,
    out_dir: Path,
    *,
    fps: int = DEFAULT_FPS,
    max_flicker: int = 0,
    max_jumps: int = 0,
    max_reversals: int = 0,
    max_blank_ratio: float = 0.35,
    max_sustained_blank: int = 0,
    max_frozen_runs: int = 0,
    frozen_threshold_s: float = 8.0,
) -> dict[str, Any]:
    if np is None or Image is None:
        raise SimWatchError("numpy and Pillow (PIL) are required for `cantrip sim watch` frame analysis.")
    video_path = video_path.resolve()
    if not video_path.is_file() or video_path.stat().st_size == 0:
        raise SimWatchError(f"Video file missing or empty: {video_path}")

    out_dir.mkdir(parents=True, exist_ok=True)
    meta = probe_video(video_path)
    src_w, src_h = meta["width"], meta["height"]
    sample_fps = max(5, min(int(fps), 120))
    scaled_w = ANALYSIS_WIDTH
    scaled_h = max(32, int(round(src_h * (scaled_w / float(src_w)))) & ~1)

    # Interior viewport crop (excludes status bar clock at top and home indicator at bottom).
    y0, y1 = int(scaled_h * 0.11), max(int(scaled_h * 0.88), int(scaled_h * 0.11) + 16)
    x0, x1 = int(scaled_w * 0.06), max(int(scaled_w * 0.94), int(scaled_w * 0.06) + 16)
    crop_h = y1 - y0
    frame_bytes = scaled_w * scaled_h

    ffmpeg = find_ffmpeg()
    cmd = [
        ffmpeg,
        "-v",
        "error",
        "-i",
        str(video_path),
        "-vf",
        f"fps={sample_fps},scale={scaled_w}:{scaled_h}:flags=area",
        "-f",
        "rawvideo",
        "-pix_fmt",
        "gray",
        "-",
    ]

    flicker_window = max(2, int(round(0.25 * sample_fps)))
    reversal_window = max(2, int(round(0.18 * sample_fps)))
    jump_threshold_px = max(16, int(round(crop_h * 0.28)))
    reversal_min_px = max(12, int(round(crop_h * 0.056)))
    sustained_blank_frames = max(3, int(round(0.50 * sample_fps)))
    frozen_run_frames = max(5, int(round(max(0.5, frozen_threshold_s) * sample_fps)))
    launch_splash_grace_frames = int(round(1.50 * sample_fps))

    flicker_events: list[dict[str, Any]] = []
    scroll_jump_events: list[dict[str, Any]] = []
    scroll_reversal_events: list[dict[str, Any]] = []
    sustained_blank_events: list[dict[str, Any]] = []
    frozen_runs: list[dict[str, Any]] = []

    frame_count = 0
    blank_frame_count = 0
    longest_blank_run = 0
    current_blank_run = 0
    current_blank_start = 0
    saw_non_blank = False
    first_non_blank_idx: int | None = None
    last_non_blank_idx: int | None = None
    first_motion_idx: int | None = None
    last_motion_idx: int | None = None
    first_sustained_motion_idx: int | None = None
    motion_burst_frames: deque[int] = deque()

    current_frozen_run = 0
    current_frozen_start = 0
    longest_frozen_run = 0
    unique_motion_frames = 0
    peak_delta_frame = (0, 0.0)

    prev_crop: np.ndarray | None = None
    prev_sig: np.ndarray | None = None
    flicker_candidates: list[dict[str, Any]] = []
    last_flicker_end = -flicker_window
    recent_shifts: deque[tuple[int, int, float]] = deque(maxlen=reversal_window + 2)
    last_reversal_frame = -reversal_window

    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    assert proc.stdout is not None
    try:
        while True:
            raw = proc.stdout.read(frame_bytes)
            if len(raw) < frame_bytes:
                break
            idx = frame_count
            frame_count += 1
            ts = round(idx / float(sample_fps), 3)

            gray = np.frombuffer(raw, dtype=np.uint8).reshape((scaled_h, scaled_w))
            crop = gray[y0:y1, x0:x1].astype(np.float32)

            std = float(crop.std())
            is_blank = std < 2.5
            if is_blank:
                blank_frame_count += 1
                if current_blank_run == 0:
                    current_blank_start = idx
                current_blank_run += 1
                if current_blank_run > longest_blank_run:
                    longest_blank_run = current_blank_run
            else:
                if current_blank_run >= sustained_blank_frames and (
                    saw_non_blank or current_blank_start >= launch_splash_grace_frames
                ):
                    sustained_blank_events.append(
                        {
                            "frame_start": current_blank_start,
                            "frame_end": idx - 1,
                            "timestamp_s": round(current_blank_start / float(sample_fps), 3),
                            "duration_ms": round((current_blank_run / float(sample_fps)) * 1000.0, 1),
                        }
                    )
                current_blank_run = 0
                saw_non_blank = True
                if first_non_blank_idx is None:
                    first_non_blank_idx = idx
                last_non_blank_idx = idx

            if prev_crop is not None:
                diff_prev = float(np.abs(crop - prev_crop).mean())
                if diff_prev > peak_delta_frame[1]:
                    peak_delta_frame = (idx, diff_prev)
                if diff_prev < 0.15:
                    if current_frozen_run == 0:
                        current_frozen_start = idx
                    current_frozen_run += 1
                    if current_frozen_run > longest_frozen_run:
                        longest_frozen_run = current_frozen_run
                else:
                    if current_frozen_run >= frozen_run_frames:
                        frozen_runs.append(
                            {
                                "frame_start": current_frozen_start,
                                "frame_end": idx - 1,
                                "timestamp_s": round(current_frozen_start / float(sample_fps), 3),
                                "duration_ms": round((current_frozen_run / float(sample_fps)) * 1000.0, 1),
                            }
                        )
                    current_frozen_run = 0
                if diff_prev >= 0.35:
                    unique_motion_frames += 1
                    if diff_prev >= 1.5:
                        if first_motion_idx is None:
                            first_motion_idx = max(0, idx - 1)
                        last_motion_idx = idx
                        if first_sustained_motion_idx is None:
                            motion_burst_frames.append(idx)
                            while motion_burst_frames and (idx - motion_burst_frames[0]) > sample_fps:
                                motion_burst_frames.popleft()
                            if len(motion_burst_frames) >= 5:
                                first_sustained_motion_idx = motion_burst_frames[0]

                # 1. Estimate vertical scroll displacement (dy) first so flicker detection ignores
                #    continuous monotonic scrolling across visually similar repeating rows.
                sig = _vertical_signature(crop)
                frame_dy = 0
                frame_corr = 0.0
                if diff_prev >= 0.25 and not is_blank and prev_sig is not None:
                    frame_dy, frame_corr = _estimate_vertical_shift(prev_sig, sig, max_lag=int(crop_h * 0.45))
                    if frame_corr < 0.80:
                        frame_dy = 0

                # 2. Check active A->B->A flicker candidates (< 250ms).
                remaining_candidates: list[dict[str, Any]] = []
                matched_flicker = False
                for cand in flicker_candidates:
                    age = idx - cand["a_index"]
                    if age > flicker_window:
                        continue
                    cand["net_dy"] = cand.get("net_dy", 0) + frame_dy
                    if idx > cand["b_index"] and diff_prev >= 6.0:
                        cand["motion_frames"] = cand.get("motion_frames", 0) + 1
                    if idx > cand["b_index"] and not matched_flicker and idx > last_flicker_end + 1:
                        revert_delta = float(np.abs(crop - cand["a_crop"]).mean())
                        b_to_curr = float(np.abs(crop - cand["b_crop"]).mean())
                        # Genuine A->B->A flicker snaps back cleanly to A with near-zero net
                        # vertical shift and without sustained frame-by-frame scrolling motion.
                        if (
                            abs(cand["net_dy"]) < 18
                            and cand.get("motion_frames", 0) <= 3
                            and revert_delta <= min(2.2, 0.25 * cand["peak_delta"])
                            and b_to_curr >= 0.65 * cand["peak_delta"]
                        ):
                            flicker_events.append(
                                {
                                    "frame_start": cand["a_index"],
                                    "frame_peak": cand["b_index"],
                                    "frame_end": idx,
                                    "timestamp_s": round(cand["b_index"] / float(sample_fps), 3),
                                    "duration_ms": round((age / float(sample_fps)) * 1000.0, 1),
                                    "peak_delta": round(cand["peak_delta"], 2),
                                    "revert_delta": round(revert_delta, 2),
                                }
                            )
                            last_flicker_end = idx
                            matched_flicker = True
                            continue
                    if not matched_flicker:
                        remaining_candidates.append(cand)
                flicker_candidates = remaining_candidates

                if diff_prev >= 16.0 and idx > last_flicker_end:
                    flicker_candidates.append(
                        {
                            "a_index": idx - 1,
                            "b_index": idx,
                            "a_crop": prev_crop.copy(),
                            "b_crop": crop.copy(),
                            "peak_delta": diff_prev,
                            "net_dy": frame_dy,
                        }
                    )
                    if len(flicker_candidates) > 12:
                        flicker_candidates = flicker_candidates[-12:]

                # 3. Detect unexpected instantaneous vertical scroll jumps / rapid reversals.
                if frame_dy != 0 and frame_corr >= 0.80:
                    dy, corr = frame_dy, frame_corr
                    if abs(dy) >= jump_threshold_px:
                        # Confirm rigid 2D vertical translation (filters SpringBoard app-launch
                        # zoom / modal fade transitions whose 1D row means correlate spuriously).
                        abs_dy = abs(dy)
                        if dy > 0:
                            overlap_mae = float(np.abs(prev_crop[:-abs_dy, :] - crop[abs_dy:, :]).mean())
                        else:
                            overlap_mae = float(np.abs(prev_crop[abs_dy:, :] - crop[:-abs_dy, :]).mean())
                        if overlap_mae <= 14.0:
                            scroll_jump_events.append(
                                {
                                    "frame": idx,
                                    "timestamp_s": ts,
                                    "dy_scaled_px": int(dy),
                                    "viewport_fraction": round(abs(dy) / float(crop_h), 3),
                                    "correlation": round(corr, 3),
                                }
                            )
                    recent_shifts.append((idx, dy, corr))
                    while recent_shifts and (idx - recent_shifts[0][0]) > reversal_window:
                        recent_shifts.popleft()

                    # Rapid reversal check: strong motion in one direction followed immediately
                    # (<180ms) by sharp opposite-sign snap in the last 1-3 frames.
                    if idx - last_reversal_frame > reversal_window and len(recent_shifts) >= 2:
                        recent_tail = [s for s in recent_shifts if idx - s[0] <= 2]
                        earlier = [s for s in recent_shifts if idx - s[0] > 2]
                        tail_sum = sum(s[1] for s in recent_tail)
                        earlier_sum = sum(s[1] for s in earlier)
                        if (
                            earlier_sum != 0
                            and tail_sum != 0
                            and (earlier_sum > 0) != (tail_sum > 0)
                            and abs(earlier_sum) >= reversal_min_px
                            and abs(tail_sum) >= reversal_min_px
                        ):
                            scroll_reversal_events.append(
                                {
                                    "frame": idx,
                                    "timestamp_s": ts,
                                    "prior_dy_px": int(earlier_sum),
                                    "reversal_dy_px": int(tail_sum),
                                    "viewport_fraction": round(abs(tail_sum) / float(crop_h), 3),
                                    "correlation": round(corr, 3),
                                }
                            )
                            last_reversal_frame = idx
                            recent_shifts.clear()
                elif is_blank:
                    sig = None
                prev_sig = sig
            else:
                prev_sig = _vertical_signature(crop) if not is_blank else None

            prev_crop = crop
    finally:
        proc.stdout.close()
        stderr_out = (proc.stderr.read() if proc.stderr else b"").decode("utf-8", errors="replace")
        if proc.stderr:
            proc.stderr.close()
        proc.wait(timeout=30)

    if current_blank_run >= sustained_blank_frames and (
        saw_non_blank or current_blank_run == frame_count
    ):
        sustained_blank_events.append(
            {
                "frame_start": current_blank_start,
                "frame_end": max(0, frame_count - 1),
                "timestamp_s": round(current_blank_start / float(sample_fps), 3),
                "duration_ms": round((current_blank_run / float(sample_fps)) * 1000.0, 1),
            }
        )

    if proc.returncode != 0:
        raise SimWatchError(f"ffmpeg decode failed ({proc.returncode}): {stderr_out.strip()}")
    if frame_count == 0:
        raise SimWatchError(f"Decoded 0 frames from {video_path}")

    duration_s = round(frame_count / float(sample_fps), 3)
    blank_ratio = round(blank_frame_count / float(frame_count), 4)
    longest_blank_ms = round((longest_blank_run / float(sample_fps)) * 1000.0, 1)
    max_frozen_ms = round((longest_frozen_run / float(sample_fps)) * 1000.0, 1)
    # Active frozen runs occur strictly between sustained app motion start and last motion
    # (ignoring static SpringBoard idle periods before app launch or single-frame icon installs).
    active_window_start = first_sustained_motion_idx if first_sustained_motion_idx is not None else first_motion_idx
    active_frozen_runs = [
        run
        for run in frozen_runs
        if active_window_start is not None
        and last_motion_idx is not None
        and run["frame_start"] > active_window_start
        and run["frame_end"] < last_motion_idx
    ]
    max_active_frozen_ms = max((r["duration_ms"] for r in active_frozen_runs), default=0.0)

    # Identify worst anomaly for summary + contact sheet callout.
    worst_anomaly: dict[str, Any] | None = None
    if flicker_events:
        top = max(flicker_events, key=lambda e: e["peak_delta"])
        worst_anomaly = {"kind": "flicker", "frame": top["frame_peak"], "timestamp_s": top["timestamp_s"], "detail": top}
    elif scroll_jump_events:
        top = max(scroll_jump_events, key=lambda e: abs(e["dy_scaled_px"]))
        worst_anomaly = {"kind": "scroll_jump", "frame": top["frame"], "timestamp_s": top["timestamp_s"], "detail": top}
    elif scroll_reversal_events:
        top = max(scroll_reversal_events, key=lambda e: abs(e["reversal_dy_px"]))
        worst_anomaly = {"kind": "scroll_reversal", "frame": top["frame"], "timestamp_s": top["timestamp_s"], "detail": top}
    elif sustained_blank_events:
        top = max(sustained_blank_events, key=lambda e: e["duration_ms"])
        worst_anomaly = {"kind": "blank", "frame": top["frame_start"], "timestamp_s": top["timestamp_s"], "detail": top}
    elif active_frozen_runs:
        top = max(active_frozen_runs, key=lambda e: e["duration_ms"])
        worst_anomaly = {"kind": "frozen", "frame": top["frame_start"], "timestamp_s": top["timestamp_s"], "detail": top}

    failures: list[str] = []
    if len(flicker_events) > max_flicker:
        failures.append(f"flicker_count={len(flicker_events)} exceeds max_flicker={max_flicker}")
    if len(scroll_jump_events) > max_jumps:
        failures.append(f"scroll_jump_count={len(scroll_jump_events)} exceeds max_jumps={max_jumps}")
    if len(scroll_reversal_events) > max_reversals:
        failures.append(f"scroll_reversal_count={len(scroll_reversal_events)} exceeds max_reversals={max_reversals}")
    if blank_ratio > max_blank_ratio:
        failures.append(f"blank_frame_ratio={blank_ratio} exceeds max_blank_ratio={max_blank_ratio}")
    if len(sustained_blank_events) > max_sustained_blank:
        failures.append(
            f"sustained_blank_count={len(sustained_blank_events)} exceeds max_sustained_blank={max_sustained_blank}"
        )
    if len(active_frozen_runs) > max_frozen_runs:
        failures.append(
            f"active_frozen_run_count={len(active_frozen_runs)} exceeds max_frozen_runs={max_frozen_runs} (max {max_active_frozen_ms:.1f}ms)"
        )

    passed = len(failures) == 0
    sheet_path = out_dir / SHEET_FILENAME
    _render_contact_sheet(
        video_path=video_path,
        sheet_path=sheet_path,
        frame_count=frame_count,
        sample_fps=sample_fps,
        first_non_blank_idx=first_non_blank_idx,
        last_non_blank_idx=last_non_blank_idx,
        first_motion_idx=first_motion_idx,
        last_motion_idx=last_motion_idx,
        flicker_events=flicker_events,
        scroll_jump_events=scroll_jump_events,
        scroll_reversal_events=scroll_reversal_events,
        sustained_blank_events=sustained_blank_events,
        peak_delta_frame=peak_delta_frame,
        summary_line=(
            f"{'PASS' if passed else 'FAIL'} | {duration_s:.2f}s @ {sample_fps}fps | "
            f"flicker={len(flicker_events)} jumps={len(scroll_jump_events)} "
            f"reversals={len(scroll_reversal_events)} blank={blank_ratio * 100:.1f}%"
        ),
        passed=passed,
    )

    report = {
        "schema_version": REPORT_SCHEMA_VERSION,
        "video_path": str(video_path),
        "contact_sheet_path": str(sheet_path),
        "width": src_w,
        "height": src_h,
        "source_fps": meta["source_fps"],
        "sample_fps": sample_fps,
        "duration_seconds": duration_s,
        "frame_count": frame_count,
        "flicker_count": len(flicker_events),
        "flicker_events": flicker_events,
        "scroll_jump_count": len(scroll_jump_events),
        "scroll_jump_events": scroll_jump_events,
        "scroll_reversal_count": len(scroll_reversal_events),
        "scroll_reversal_events": scroll_reversal_events,
        "blank_frame_count": blank_frame_count,
        "blank_frame_ratio": blank_ratio,
        "longest_blank_ms": longest_blank_ms,
        "sustained_blank_count": len(sustained_blank_events),
        "sustained_blank_events": sustained_blank_events,
        "max_frozen_ms": max_frozen_ms,
        "active_frozen_run_count": len(active_frozen_runs),
        "active_frozen_runs": active_frozen_runs,
        "max_active_frozen_ms": max_active_frozen_ms,
        "unique_motion_frames": unique_motion_frames,
        "worst_anomaly": worst_anomaly,
        "thresholds": {
            "max_flicker": max_flicker,
            "max_jumps": max_jumps,
            "max_reversals": max_reversals,
            "max_blank_ratio": max_blank_ratio,
            "max_sustained_blank": max_sustained_blank,
            "max_frozen_runs": max_frozen_runs,
            "frozen_threshold_s": frozen_threshold_s,
        },
        "passed": passed,
        "failures": failures,
    }
    report_path = out_dir / REPORT_FILENAME
    report_path.write_text(json.dumps(report, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    return report


def _select_contact_sheet_slots(
    *,
    frame_count: int,
    first_non_blank_idx: int | None,
    last_non_blank_idx: int | None,
    first_motion_idx: int | None = None,
    last_motion_idx: int | None = None,
    flicker_events: list[dict[str, Any]],
    scroll_jump_events: list[dict[str, Any]],
    scroll_reversal_events: list[dict[str, Any]],
    sustained_blank_events: list[dict[str, Any]],
    peak_delta_frame: tuple[int, float],
    total_slots: int = 12,
) -> list[tuple[int, str, str]]:
    """Selects 12 (frame_idx, tag, severity) entries: BEFORE, DURING, worst anomalies, and AFTER."""
    last_idx = max(0, frame_count - 1)
    start_idx = first_non_blank_idx if first_non_blank_idx is not None else 0
    end_idx = last_non_blank_idx if last_non_blank_idx is not None else last_idx
    active_start = first_motion_idx if (first_motion_idx is not None and last_motion_idx is not None and last_motion_idx > first_motion_idx) else start_idx
    active_end = last_motion_idx if (first_motion_idx is not None and last_motion_idx is not None and last_motion_idx > first_motion_idx) else end_idx

    chosen: dict[int, tuple[str, str]] = {}
    chosen[active_start] = ("BEFORE", "normal")
    chosen[active_end] = ("AFTER", "normal")

    anomalies: list[tuple[int, str, str]] = []
    if flicker_events:
        top = max(flicker_events, key=lambda e: e["peak_delta"])
        anomalies.append((int(top["frame_peak"]), "WORST FLICKER", "error"))
    if scroll_jump_events:
        top = max(scroll_jump_events, key=lambda e: abs(e["dy_scaled_px"]))
        anomalies.append((int(top["frame"]), "WORST JUMP", "error"))
    if scroll_reversal_events:
        top = max(scroll_reversal_events, key=lambda e: abs(e["reversal_dy_px"]))
        anomalies.append((int(top["frame"]), "WORST REVERSAL", "warn"))
    if sustained_blank_events:
        top = max(sustained_blank_events, key=lambda e: e["duration_ms"])
        anomalies.append((int(top["frame_start"]), "WORST BLANK", "error"))
    if not anomalies and peak_delta_frame[1] > 0.5:
        anomalies.append((int(peak_delta_frame[0]), "PEAK MOTION", "info"))

    for f_idx, label, sev in anomalies[:3]:
        clamped = max(0, min(last_idx, f_idx))
        if clamped not in chosen:
            chosen[clamped] = (label, sev)

    # Fill remaining slots evenly across the active motion window [active_start, active_end].
    span = max(1, active_end - active_start)
    needed = max(0, total_slots - len(chosen))
    if needed > 0:
        for step in range(1, needed + 1):
            candidate = active_start + int(round(span * (step / float(needed + 1))))
            candidate = max(0, min(last_idx, candidate))
            # Nudge if already picked.
            offset = 0
            while candidate in chosen and offset <= last_idx:
                offset += 1
                for probe in (candidate + offset, candidate - offset):
                    if 0 <= probe <= last_idx and probe not in chosen:
                        candidate = probe
                        break
                else:
                    continue
                break
            if candidate not in chosen:
                chosen[candidate] = ("DURING", "normal")

    ordered = sorted((idx, label, sev) for idx, (label, sev) in chosen.items())
    # If very short clip (< 12 unique frames), pad by repeating last frame so layout stays 4x3.
    while len(ordered) < total_slots:
        ordered.append((end_idx, "AFTER", "normal"))
    return ordered[:total_slots]


def _render_contact_sheet(
    *,
    video_path: Path,
    sheet_path: Path,
    frame_count: int,
    sample_fps: int,
    first_non_blank_idx: int | None,
    last_non_blank_idx: int | None,
    first_motion_idx: int | None = None,
    last_motion_idx: int | None = None,
    flicker_events: list[dict[str, Any]],
    scroll_jump_events: list[dict[str, Any]],
    scroll_reversal_events: list[dict[str, Any]],
    sustained_blank_events: list[dict[str, Any]],
    peak_delta_frame: tuple[int, float],
    summary_line: str,
    passed: bool,
) -> None:
    slots = _select_contact_sheet_slots(
        frame_count=frame_count,
        first_non_blank_idx=first_non_blank_idx,
        last_non_blank_idx=last_non_blank_idx,
        first_motion_idx=first_motion_idx,
        last_motion_idx=last_motion_idx,
        flicker_events=flicker_events,
        scroll_jump_events=scroll_jump_events,
        scroll_reversal_events=scroll_reversal_events,
        sustained_blank_events=sustained_blank_events,
        peak_delta_frame=peak_delta_frame,
        total_slots=12,
    )
    unique_indices = sorted({idx for idx, _, _ in slots})
    ffmpeg = find_ffmpeg()

    extracted: dict[int, Image.Image] = {}
    with tempfile.TemporaryDirectory(prefix="cantrip-sim-watch-tiles-") as tmp:
        tmp_dir = Path(tmp)
        select_expr = "+".join(f"eq(n\\,{idx})" for idx in unique_indices)
        cmd = [
            ffmpeg,
            "-v",
            "error",
            "-i",
            str(video_path),
            "-vf",
            f"fps={sample_fps},select='{select_expr}',scale=320:-2",
            "-fps_mode",
            "passthrough",
            str(tmp_dir / "tile_%03d.png"),
        ]
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=60)
        tile_files = sorted(tmp_dir.glob("tile_*.png"))
        if proc.returncode != 0 or not tile_files:
            # Fallback: extract per-timestamp via fast `-ss` seeks.
            for idx in unique_indices:
                ts = idx / float(sample_fps)
                out_tile = tmp_dir / f"seek_{idx:05d}.png"
                subprocess.run(
                    [
                        ffmpeg,
                        "-v",
                        "error",
                        "-ss",
                        f"{ts:.3f}",
                        "-i",
                        str(video_path),
                        "-frames:v",
                        "1",
                        "-vf",
                        "scale=320:-2",
                        str(out_tile),
                    ],
                    capture_output=True,
                    timeout=30,
                )
                if out_tile.is_file():
                    with Image.open(out_tile) as im:
                        extracted[idx] = im.convert("RGB")
        else:
            for idx, path in zip(unique_indices, tile_files):
                with Image.open(path) as im:
                    extracted[idx] = im.convert("RGB")

    if not extracted:
        raise SimWatchError("Could not extract any contact-sheet frames from video.")

    sample_im = next(iter(extracted.values()))
    tile_w, tile_h = sample_im.size
    cols, rows = 4, 3
    header_h = 48
    label_h = 28
    pad = 12
    cell_w = tile_w
    cell_h = tile_h + label_h
    canvas_w = pad + cols * (cell_w + pad)
    canvas_h = header_h + pad + rows * (cell_h + pad)

    sheet = Image.new("RGB", (canvas_w, canvas_h), (18, 20, 26))
    draw = ImageDraw.Draw(sheet)
    font = ImageFont.load_default()

    # Header bar
    header_bg = (22, 68, 44) if passed else (112, 28, 32)
    draw.rectangle([(0, 0), (canvas_w, header_h)], fill=header_bg)
    draw.text((14, 16), f"cantrip sim watch  |  {summary_line}", fill=(245, 248, 250), font=font)

    badge_colors = {
        "normal": (38, 42, 54),
        "info": (34, 68, 112),
        "warn": (146, 94, 18),
        "error": (162, 34, 42),
    }

    fallback_im = sample_im
    for slot_i, (frame_idx, tag, severity) in enumerate(slots):
        col = slot_i % cols
        row = slot_i // cols
        x = pad + col * (cell_w + pad)
        y = header_h + pad + row * (cell_h + pad)
        ts = frame_idx / float(sample_fps)

        # Label bar above tile
        bar_color = badge_colors.get(severity, (38, 42, 54))
        draw.rectangle([(x, y), (x + cell_w, y + label_h)], fill=bar_color)
        draw.text(
            (x + 8, y + 8),
            f"#{slot_i + 1:02d} {tag}  ·  {ts:.2f}s (f{frame_idx})",
            fill=(245, 248, 252),
            font=font,
        )

        tile = extracted.get(frame_idx, fallback_im)
        if tile.size != (tile_w, tile_h):
            tile = tile.resize((tile_w, tile_h))
        sheet.paste(tile, (x, y + label_h))
        border_col = (220, 72, 72) if severity == "error" else (70, 76, 92)
        draw.rectangle([(x, y), (x + cell_w - 1, y + cell_h - 1)], outline=border_col, width=2 if severity == "error" else 1)

    sheet.save(sheet_path, format="PNG", optimize=True)


def _parse_multidisplay_candidates(stderr_text: str) -> list[str]:
    """Extracts `--display=<id>` options from simctl's multi-display error message (e.g. iPhone Duo)."""
    found: list[str] = []
    for line in stderr_text.splitlines():
        token = "--display="
        idx = line.find(token)
        if idx < 0:
            continue
        rest = line[idx + len(token) :].strip().split()
        if rest:
            disp = rest[0].strip()
            if disp and disp not in found:
                found.append(disp)
    return found


def _resolve_display(udid: str, requested_display: str | None) -> str | None:
    """Auto-selects the active lit display on multi-display simulators (e.g. iPhone Duo)."""
    if requested_display:
        return requested_display
    with tempfile.TemporaryDirectory(prefix="cantrip-sim-disp-") as tmp:
        probe_path = Path(tmp) / "probe.png"
        probe = subprocess.run(
            ["xcrun", "simctl", "io", udid, "screenshot", "--type=png", str(probe_path)],
            capture_output=True,
            text=True,
            timeout=15,
        )
        if probe.returncode == 0:
            return None
        candidates = _parse_multidisplay_candidates((probe.stderr or "") + "\n" + (probe.stdout or ""))
        if not candidates:
            return None
        best_display = candidates[0]
        best_score = -1.0
        for disp in candidates:
            shot = Path(tmp) / f"disp_{disp}.png"
            r = subprocess.run(
                ["xcrun", "simctl", "io", udid, "screenshot", "--type=png", f"--display={disp}", str(shot)],
                capture_output=True,
                text=True,
                timeout=15,
            )
            if r.returncode != 0 or not shot.is_file():
                continue
            try:
                if Image is not None and np is not None:
                    with Image.open(shot) as im:
                        arr = np.asarray(im.convert("L").resize((120, 120)), dtype=np.float32)
                    score = float(arr.std()) + (0.01 * float(arr.mean()))
                else:
                    score = float(shot.stat().st_size)
                if score > best_score:
                    best_score = score
                    best_display = disp
            except Exception:
                continue
        print(
            f"[sim-watch] multi-display simulator detected ({', '.join(candidates)}); selecting --display={best_display}",
            file=sys.stderr,
        )
        return best_display


def _start_recorder(
    udid: str,
    video_path: Path,
    *,
    display: str | None = None,
    detach: bool = False,
) -> subprocess.Popen[bytes]:
    video_path.parent.mkdir(parents=True, exist_ok=True)
    if video_path.exists():
        video_path.unlink()
    resolved_display = _resolve_display(udid, display)
    cmd = ["xcrun", "simctl", "io", udid, "recordVideo", "--codec=h264", "--force"]
    if resolved_display:
        cmd.append(f"--display={resolved_display}")
    cmd.append(str(video_path))
    return subprocess.Popen(
        cmd,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.PIPE if not detach else subprocess.DEVNULL,
        start_new_session=detach,
    )


def _stop_recorder_pid(pid: int, timeout_s: float = 12.0) -> None:
    try:
        os.kill(pid, signal.SIGINT)
    except ProcessLookupError:
        return
    deadline = time.monotonic() + timeout_s
    while time.monotonic() < deadline:
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return
        time.sleep(0.1)
    try:
        os.kill(pid, signal.SIGTERM)
    except ProcessLookupError:
        return
    time.sleep(0.5)


def _stop_recorder_proc(proc: subprocess.Popen[bytes], timeout_s: float = 12.0) -> None:
    if proc.poll() is not None:
        return
    try:
        proc.send_signal(signal.SIGINT)
    except ProcessLookupError:
        return
    try:
        proc.wait(timeout=timeout_s)
    except subprocess.TimeoutExpired:
        proc.terminate()
        try:
            proc.wait(timeout=3.0)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait(timeout=2.0)


def _print_report(report: dict[str, Any], as_json: bool) -> None:
    if as_json:
        print(json.dumps(report, indent=2, sort_keys=True))
        return
    status = "PASS" if report["passed"] else "FAIL"
    print(
        f"[sim-watch] {status}: {report['duration_seconds']:.2f}s ({report['frame_count']} frames @ {report['sample_fps']}fps) "
        f"flicker={report['flicker_count']} jumps={report['scroll_jump_count']} "
        f"reversals={report['scroll_reversal_count']} blank={report['blank_frame_ratio'] * 100:.1f}%"
    )
    print(f"[sim-watch] video:         {report['video_path']}")
    print(f"[sim-watch] contact-sheet: {report['contact_sheet_path']}")
    print(f"[sim-watch] report:        {Path(report['contact_sheet_path']).parent / REPORT_FILENAME}")
    for failure in report.get("failures") or []:
        print(f"[sim-watch] FAILURE: {failure}", file=sys.stderr)


def cmd_start(args: argparse.Namespace) -> int:
    out_dir = Path(args.out).expanduser().resolve()
    out_dir.mkdir(parents=True, exist_ok=True)
    state_path = out_dir / STATE_FILENAME
    if state_path.is_file():
        raise SimWatchError(f"Recording already active in {out_dir} ({state_path} exists). Run `stop` first.")
    video_path = out_dir / VIDEO_FILENAME
    proc = _start_recorder(args.udid, video_path, display=args.display, detach=True)
    time.sleep(0.4)
    if proc.poll() is not None:
        raise SimWatchError(f"`xcrun simctl io {args.udid} recordVideo` exited immediately ({proc.returncode}). Is the simulator booted?")
    state = {
        "pid": proc.pid,
        "udid": args.udid,
        "video_path": str(video_path),
        "started_at": time.time(),
        "fps": args.fps,
        "max_seconds": args.max_seconds,
    }
    state_path.write_text(json.dumps(state, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    if args.json:
        print(json.dumps(state, indent=2, sort_keys=True))
    else:
        print(f"[sim-watch] recording simulator {args.udid} (pid {proc.pid}) -> {video_path}")
    return 0


def cmd_stop(args: argparse.Namespace) -> int:
    out_dir = Path(args.out).expanduser().resolve()
    state_path = out_dir / STATE_FILENAME
    if not state_path.is_file():
        raise SimWatchError(f"No active recording state found at {state_path}")
    state = json.loads(state_path.read_text(encoding="utf-8"))
    pid = int(state["pid"])
    video_path = Path(state.get("video_path") or (out_dir / VIDEO_FILENAME))
    fps = int(args.fps or state.get("fps") or DEFAULT_FPS)
    _stop_recorder_pid(pid)
    state_path.unlink(missing_ok=True)
    # Wait briefly for file size to stabilize after moov atom flush.
    for _ in range(20):
        if video_path.is_file() and video_path.stat().st_size > 1024:
            break
        time.sleep(0.1)
    report = analyze_video(
        video_path,
        out_dir,
        fps=fps,
        max_flicker=args.max_flicker,
        max_jumps=args.max_jumps,
        max_reversals=args.max_reversals,
        max_blank_ratio=args.max_blank_ratio,
        max_sustained_blank=args.max_sustained_blank,
        max_frozen_runs=args.max_frozen_runs,
        frozen_threshold_s=args.frozen_threshold_seconds,
    )
    _print_report(report, args.json)
    if args.fail_on_anomaly and not report["passed"]:
        return 3
    return 0


def cmd_analyze(args: argparse.Namespace) -> int:
    out_dir = Path(args.out).expanduser().resolve()
    video_path = Path(args.video).expanduser().resolve() if args.video else (out_dir / VIDEO_FILENAME)
    report = analyze_video(
        video_path,
        out_dir,
        fps=args.fps,
        max_flicker=args.max_flicker,
        max_jumps=args.max_jumps,
        max_reversals=args.max_reversals,
        max_blank_ratio=args.max_blank_ratio,
        max_sustained_blank=args.max_sustained_blank,
        max_frozen_runs=args.max_frozen_runs,
        frozen_threshold_s=args.frozen_threshold_seconds,
    )
    _print_report(report, args.json)
    if args.fail_on_anomaly and not report["passed"]:
        return 3
    return 0


def _run_command(command: list[str], timeout: float | None) -> int:
    """Runs `command` in its own process group and leaves none of it behind. `xcodebuild` may be a
    wrapper around the real one, which outlived a timeout and kept its Simulator in use."""
    proc = subprocess.Popen(command, start_new_session=True)
    try:
        return proc.wait(timeout=timeout)
    finally:
        if proc.poll() is None:
            for sig in (signal.SIGTERM, signal.SIGKILL):
                try:
                    os.killpg(proc.pid, sig)
                except (ProcessLookupError, PermissionError):  # nobody left (macOS: EPERM for zombies)
                    break
                try:
                    proc.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    pass


def cmd_run(args: argparse.Namespace, wrapped_cmd: list[str]) -> int:
    if not wrapped_cmd:
        raise SimWatchError("Missing command after `--`. Example: cantrip sim watch --udid <UDID> --out <dir> -- <cmd...>")
    out_dir = Path(args.out).expanduser().resolve()
    out_dir.mkdir(parents=True, exist_ok=True)
    video_path = out_dir / VIDEO_FILENAME
    recorder = _start_recorder(args.udid, video_path, display=args.display, detach=False)
    for _ in range(8):
        time.sleep(0.15)
        if recorder.poll() is not None:
            err = (recorder.stderr.read() if recorder.stderr else b"").decode("utf-8", errors="replace").strip()
            raise SimWatchError(f"Failed to start simctl recordVideo on {args.udid}: {err}")

    cmd_rc = 1
    try:
        cmd_rc = _run_command(wrapped_cmd, args.max_seconds if args.max_seconds > 0 else None)
    except subprocess.TimeoutExpired:
        cmd_rc = 124
        print(f"[sim-watch] wrapped command timed out after {args.max_seconds}s", file=sys.stderr)
    finally:
        # Let one final beat settle on screen before stopping the recording.
        time.sleep(0.25)
        _stop_recorder_proc(recorder)
        if recorder.stderr:
            recorder.stderr.close()

    for _ in range(25):
        if video_path.is_file() and video_path.stat().st_size > 1024:
            break
        time.sleep(0.1)

    report = analyze_video(
        video_path,
        out_dir,
        fps=args.fps,
        max_flicker=args.max_flicker,
        max_jumps=args.max_jumps,
        max_reversals=args.max_reversals,
        max_blank_ratio=args.max_blank_ratio,
        max_sustained_blank=args.max_sustained_blank,
        max_frozen_runs=args.max_frozen_runs,
        frozen_threshold_s=args.frozen_threshold_seconds,
    )
    report["command"] = wrapped_cmd
    report["command_exit_code"] = cmd_rc
    (out_dir / REPORT_FILENAME).write_text(json.dumps(report, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    _print_report(report, args.json)
    if cmd_rc != 0:
        return cmd_rc
    if args.fail_on_anomaly and not report["passed"]:
        return 3
    return 0


def _add_threshold_args(parser: argparse.ArgumentParser) -> None:
    parser.add_argument("--fps", type=int, default=DEFAULT_FPS, help="Analysis sampling FPS (default 60)")
    parser.add_argument("--max-flicker", type=int, default=0, help="Allowed A->B->A flicker events (<250ms)")
    parser.add_argument("--max-jumps", type=int, default=0, help="Allowed instantaneous vertical scroll jumps")
    parser.add_argument("--max-reversals", type=int, default=0, help="Allowed rapid scroll reversal events")
    parser.add_argument("--max-blank-ratio", type=float, default=0.35, help="Max fraction of blank frames")
    parser.add_argument("--max-sustained-blank", type=int, default=0, help="Allowed >=500ms blank frame spans")
    parser.add_argument("--max-frozen-runs", type=int, default=0, help="Allowed active-session frozen frame runs")
    parser.add_argument("--frozen-threshold-seconds", type=float, default=8.0, help="Seconds of identical active frames counted as a freeze")
    parser.add_argument("--fail-on-anomaly", action="store_true", help="Exit non-zero (3) if thresholds fail")
    parser.add_argument("--json", action="store_true", help="Print JSON output")


def main(argv: Sequence[str] | None = None) -> int:
    raw = list(sys.argv[1:] if argv is None else argv)
    wrapped_cmd: list[str] = []
    if "--" in raw:
        sep = raw.index("--")
        wrapped_cmd = raw[sep + 1 :]
        raw = raw[:sep]

    # Implicit wrapper form: `sim-watch.py --udid ... --out ... -- <cmd...>`
    if raw and raw[0] not in ("run", "start", "stop", "analyze", "-h", "--help"):
        raw = ["run"] + raw

    parser = argparse.ArgumentParser(prog="cantrip sim watch", description="Record and analyze iOS Simulator video.")
    sub = parser.add_subparsers(dest="subcommand", required=True)

    p_run = sub.add_parser("run", help="Record simulator video while running a command, then analyze.")
    p_run.add_argument("--udid", required=True, help="Leased simulator UDID")
    p_run.add_argument("--out", required=True, help="Output directory for recording.mp4, report.json, contact-sheet.png")
    p_run.add_argument("--display", default=None, help="Optional simctl --display value")
    p_run.add_argument("--max-seconds", type=int, default=DEFAULT_MAX_SECONDS, help="Command timeout seconds")
    _add_threshold_args(p_run)

    p_start = sub.add_parser("start", help="Start background simulator video recording.")
    p_start.add_argument("--udid", required=True, help="Leased simulator UDID")
    p_start.add_argument("--out", required=True, help="Output directory")
    p_start.add_argument("--display", default=None, help="Optional simctl --display value")
    p_start.add_argument("--fps", type=int, default=DEFAULT_FPS)
    p_start.add_argument("--max-seconds", type=int, default=DEFAULT_MAX_SECONDS)
    p_start.add_argument("--json", action="store_true")

    p_stop = sub.add_parser("stop", help="Stop active simulator recording and analyze it.")
    p_stop.add_argument("--out", required=True, help="Output directory passed to `start`")
    _add_threshold_args(p_stop)

    p_analyze = sub.add_parser("analyze", help="Analyze an existing simulator recording MP4.")
    p_analyze.add_argument("--video", default=None, help="Path to MP4 (default: <out>/recording.mp4)")
    p_analyze.add_argument("--out", required=True, help="Output directory for report.json & contact-sheet.png")
    _add_threshold_args(p_analyze)

    args = parser.parse_args(raw)
    try:
        if args.subcommand == "run":
            return cmd_run(args, wrapped_cmd)
        if args.subcommand == "start":
            return cmd_start(args)
        if args.subcommand == "stop":
            return cmd_stop(args)
        if args.subcommand == "analyze":
            return cmd_analyze(args)
        return 2
    except SimWatchError as exc:
        print(f"[sim-watch] ERROR: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
