"""Unit tests for Scripts/sim-watch.py frame analysis, anomaly detection, and contact-sheet rendering."""
import importlib.machinery
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

import numpy as np
from PIL import Image

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parents[2]


def load_sim_watch():
    path = ROOT / "Scripts" / "sim-watch.py"
    loader = importlib.machinery.SourceFileLoader("sim_watch_mod", str(path))
    spec = importlib.util.spec_from_loader("sim_watch_mod", loader)
    mod = importlib.util.module_from_spec(spec)
    loader.exec_module(mod)
    return mod


def _make_striped_transcript_canvas(width: int, height: int) -> np.ndarray:
    """Builds a high-contrast synthetic scrollable chat transcript canvas."""
    canvas = np.full((height, width, 3), 24, dtype=np.uint8)
    rng = np.random.default_rng(42)
    y = 20
    bubble_idx = 0
    while y < height - 60:
        bh = 44 + (bubble_idx % 4) * 26
        is_user = (bubble_idx % 3 == 0)
        x0 = width // 3 if is_user else 18
        x1 = width - 18 if is_user else int(width * 0.82)
        color = (38, 92, 195) if is_user else (52, 56, 68)
        canvas[y : min(height, y + bh), x0:x1] = color
        # Fake horizontal text bars with distinct per-bubble rhythm for strong 1D correlation.
        for ly in range(y + 10, min(height - 6, y + bh - 8), 10):
            line_w = int((x1 - x0 - 18) * (0.45 + 0.5 * rng.random()))
            canvas[ly : ly + 4, x0 + 9 : x0 + 9 + line_w] = (218, 224, 232)
        y += bh + 18
        bubble_idx += 1
    return canvas


def _encode_frames_to_mp4(frames: list[np.ndarray], out_mp4: Path, fps: int = 30) -> None:
    h, w, _ = frames[0].shape
    ffmpeg = load_sim_watch().find_ffmpeg()
    proc = subprocess.Popen(
        [
            ffmpeg,
            "-y",
            "-v",
            "error",
            "-f",
            "rawvideo",
            "-pix_fmt",
            "rgb24",
            "-s",
            f"{w}x{h}",
            "-r",
            str(fps),
            "-i",
            "-",
            "-c:v",
            "libx264",
            "-pix_fmt",
            "yuv420p",
            "-crf",
            "16",
            str(out_mp4),
        ],
        stdin=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    assert proc.stdin is not None
    for frame in frames:
        proc.stdin.write(frame.tobytes())
    proc.stdin.close()
    err = (proc.stderr.read() if proc.stderr else b"").decode("utf-8", errors="replace")
    if proc.stderr:
        proc.stderr.close()
    rc = proc.wait(timeout=30)
    if rc != 0:
        raise RuntimeError(f"ffmpeg encode failed ({rc}): {err}")


class SimWatchAnalyzerTests(unittest.TestCase):
    mod = load_sim_watch()

    def test_smooth_scroll_passes_and_generates_contact_sheet_and_report(self):
        w, h = 240, 480
        canvas = _make_striped_transcript_canvas(w, 1600)
        # Smooth upward swipe (content moves steadily by +4 px/frame across 45 frames = 1.5s @ 30fps).
        frames = [canvas[y : y + h, :] for y in range(200, 200 + 45 * 4, 4)]
        with tempfile.TemporaryDirectory(prefix="sim-watch-smooth-") as tmp:
            out = Path(tmp)
            mp4 = out / "recording.mp4"
            _encode_frames_to_mp4(frames, mp4, fps=30)
            report = self.mod.analyze_video(mp4, out, fps=30)

            self.assertTrue(report["passed"], report)
            self.assertEqual(report["flicker_count"], 0)
            self.assertEqual(report["scroll_jump_count"], 0)
            self.assertEqual(report["scroll_reversal_count"], 0)
            self.assertEqual(report["sustained_blank_count"], 0)
            self.assertGreaterEqual(report["frame_count"], 40)

            report_json = out / "report.json"
            sheet_png = out / "contact-sheet.png"
            self.assertTrue(report_json.is_file())
            self.assertTrue(sheet_png.is_file())
            parsed = json.loads(report_json.read_text(encoding="utf-8"))
            self.assertEqual(parsed["passed"], True)
            with Image.open(sheet_png) as im:
                self.assertGreater(im.width, 800, "4-column contact sheet must be wide enough for visual inspection")
                self.assertGreater(im.height, 800, "3-row contact sheet must render 12 labeled tiles")

    def test_detects_aba_flicker_under_250ms(self):
        w, h = 240, 480
        canvas = _make_striped_transcript_canvas(w, 800)
        base = canvas[80 : 80 + h, :]
        flash = np.full((h, w, 3), 240, dtype=np.uint8)
        # 30 frames: steady base, 2-frame white flash (~67ms < 250ms) reverting cleanly to base.
        frames = [base] * 12 + [flash, flash] + [base] * 16
        with tempfile.TemporaryDirectory(prefix="sim-watch-flicker-") as tmp:
            out = Path(tmp)
            mp4 = out / "recording.mp4"
            _encode_frames_to_mp4(frames, mp4, fps=30)
            report = self.mod.analyze_video(mp4, out, fps=30)

            self.assertFalse(report["passed"])
            self.assertGreaterEqual(report["flicker_count"], 1, report)
            self.assertEqual(report["worst_anomaly"]["kind"], "flicker")

    def test_detects_instantaneous_vertical_scroll_jump(self):
        w, h = 240, 480
        canvas = _make_striped_transcript_canvas(w, 1600)
        # Smoothly scroll 4px/frame, then suddenly teleport by +160px (~43% of cropped height) in ONE frame!
        frames = [canvas[100 + i * 4 : 100 + i * 4 + h, :] for i in range(15)]
        jump_y = 100 + 15 * 4 + 160
        frames += [canvas[jump_y + i * 4 : jump_y + i * 4 + h, :] for i in range(15)]
        with tempfile.TemporaryDirectory(prefix="sim-watch-jump-") as tmp:
            out = Path(tmp)
            mp4 = out / "recording.mp4"
            _encode_frames_to_mp4(frames, mp4, fps=30)
            report = self.mod.analyze_video(mp4, out, fps=30)

            self.assertFalse(report["passed"])
            self.assertGreaterEqual(report["scroll_jump_count"], 1, report)

    def test_detects_rapid_scroll_reversal_bounce(self):
        w, h = 240, 480
        canvas = _make_striped_transcript_canvas(w, 1600)
        # Scroll downward (+10 px/frame for 6 frames), then snap back upward (-28 px over 2 frames) inside <180ms!
        ys = [400 + i * 10 for i in range(10)]
        ys += [ys[-1] - 14, ys[-1] - 28]
        ys += [ys[-1] + i * 6 for i in range(1, 15)]
        frames = [canvas[y : y + h, :] for y in ys]
        with tempfile.TemporaryDirectory(prefix="sim-watch-reversal-") as tmp:
            out = Path(tmp)
            mp4 = out / "recording.mp4"
            _encode_frames_to_mp4(frames, mp4, fps=30)
            report = self.mod.analyze_video(mp4, out, fps=30)

            self.assertFalse(report["passed"])
            self.assertGreaterEqual(report["scroll_reversal_count"], 1, report)

    def test_detects_sustained_blank_screen(self):
        w, h = 240, 480
        canvas = _make_striped_transcript_canvas(w, 800)
        base = canvas[40 : 40 + h, :]
        blank = np.zeros((h, w, 3), dtype=np.uint8)
        # 10 non-blank frames, then 20 solid black frames (667ms >= 500ms), then 10 non-blank.
        frames = [base] * 10 + [blank] * 20 + [base] * 10
        with tempfile.TemporaryDirectory(prefix="sim-watch-blank-") as tmp:
            out = Path(tmp)
            mp4 = out / "recording.mp4"
            _encode_frames_to_mp4(frames, mp4, fps=30)
            report = self.mod.analyze_video(mp4, out, fps=30)

            self.assertFalse(report["passed"])
            self.assertGreaterEqual(report["sustained_blank_count"], 1, report)
            self.assertGreater(report["blank_frame_ratio"], 0.4)

    def test_detects_mid_session_frozen_hang(self):
        w, h = 240, 480
        canvas = _make_striped_transcript_canvas(w, 1200)
        # 10 moving frames, then 45 identical frozen frames (1.5s >= 1.0s threshold), then 10 moving frames.
        frames = [canvas[100 + i * 4 : 100 + i * 4 + h, :] for i in range(10)]
        frozen = canvas[140 : 140 + h, :]
        frames += [frozen] * 45
        frames += [canvas[140 + i * 4 : 140 + i * 4 + h, :] for i in range(1, 11)]
        with tempfile.TemporaryDirectory(prefix="sim-watch-frozen-") as tmp:
            out = Path(tmp)
            mp4 = out / "recording.mp4"
            _encode_frames_to_mp4(frames, mp4, fps=30)
            report = self.mod.analyze_video(mp4, out, fps=30, max_frozen_runs=0, frozen_threshold_s=1.0)

            self.assertFalse(report["passed"])
            self.assertGreaterEqual(report["active_frozen_run_count"], 1, report)
            self.assertEqual(report["worst_anomaly"]["kind"], "frozen")

    def test_a_timed_out_command_leaves_no_child_behind(self):
        with tempfile.TemporaryDirectory(prefix="sim-watch-timeout-") as tmp:
            pid_file = Path(tmp) / "pid"
            # A wrapper whose child does the work, as the build queue's xcodebuild is.
            script = f"sleep 60 & echo $! > {pid_file}; wait"
            with self.assertRaises(subprocess.TimeoutExpired):
                self.mod._run_command(["/bin/sh", "-c", script], timeout=1.0)
            child = int(pid_file.read_text())
            for _ in range(50):
                try:
                    os.kill(child, 0)
                except ProcessLookupError:
                    return
                time.sleep(0.1)
            os.kill(child, 9)
            self.fail("the wrapper's child is still running")

    def test_a_commands_exit_code_is_returned(self):
        self.assertEqual(self.mod._run_command(["/bin/sh", "-c", "exit 7"], timeout=10), 7)

    def test_parses_multidisplay_candidates_for_duo(self):
        stderr = (
            "An error was encountered processing the command (domain=NSPOSIXErrorDomain, code=22):\n"
            "Cannot choose between 2 displays. Specify one with --display:\n"
            "    --display=3  LCD-1 (primary-1) 2007x2853\n"
            "    --display=1  LCD (primary) 1398x2034\n"
            "Invalid argument\n"
        )
        self.assertEqual(self.mod._parse_multidisplay_candidates(stderr), ["3", "1"])


if __name__ == "__main__":
    unittest.main()
