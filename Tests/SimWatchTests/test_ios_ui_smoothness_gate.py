"""Unit tests for Scripts/ios-ui-smoothness-gate.py (path scoping, xcresult validation, SHA stamps)."""
from __future__ import annotations

import importlib.util
import json
import sys
import tempfile
import time
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
GATE_PATH = REPO_ROOT / "Scripts" / "ios-ui-smoothness-gate.py"


def _load_gate_module():
    spec = importlib.util.spec_from_file_location("ios_ui_smoothness_gate", GATE_PATH)
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    sys.modules["ios_ui_smoothness_gate"] = mod
    spec.loader.exec_module(mod)
    return mod


gate = _load_gate_module()


def _load_sim_watch_tests():
    """The synthetic recordings test_sim_watch.py uses."""
    spec = importlib.util.spec_from_file_location("sim_watch_recordings", Path(__file__).with_name("test_sim_watch.py"))
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class PathScopingTests(unittest.TestCase):
    def test_non_ios_diff_skips_cleanly(self):
        should_run, matched = gate.should_run_for_diff(
            [
                "Sources/Cantrip/RemoteControl/RemoteWebApp.swift",
                "README.md",
                "Clients/CantripGatewayMac/Sources/Home/MacHomeSidebar.swift",
            ]
        )
        self.assertFalse(should_run)
        self.assertEqual(matched, [])

    def test_ios_source_or_gate_script_triggers_gate(self):
        should_run, matched = gate.should_run_for_diff(
            [
                "README.md",
                "Clients/CantripIOS/Sources/CantripTranscriptCollectionView.swift",
                "Scripts/sim-watch.py",
            ]
        )
        self.assertTrue(should_run)
        self.assertEqual(
            matched,
            [
                "Clients/CantripIOS/Sources/CantripTranscriptCollectionView.swift",
                "Scripts/sim-watch.py",
            ],
        )


class XCResultValidationTests(unittest.TestCase):
    def test_accepts_non_zero_passing_summary(self):
        counts = gate.validate_xcresult_summary(
            {
                "result": "Passed",
                "totalTestCount": 1,
                "passedTests": 1,
                "failedTests": 0,
                "skippedTests": 0,
            }
        )
        self.assertEqual(counts["passed"], 1)
        self.assertEqual(counts["total"], 1)

    def test_rejects_build_only_zero_test_run(self):
        with self.assertRaises(gate.UISmoothnessGateError) as ctx:
            gate.validate_xcresult_summary(
                {
                    "result": "Passed",
                    "totalTestCount": 0,
                    "passedTests": 0,
                    "failedTests": 0,
                    "skippedTests": 0,
                }
            )
        self.assertIn("0-test", str(ctx.exception))

    def test_rejects_skipped_test_run(self):
        with self.assertRaises(gate.UISmoothnessGateError) as ctx:
            gate.validate_xcresult_summary(
                {
                    "result": "Passed",
                    "totalTestCount": 1,
                    "passedTests": 1,
                    "failedTests": 0,
                    "skippedTests": 1,
                }
            )
        self.assertIn("skipped", str(ctx.exception).lower())

    def test_rejects_failed_test_run(self):
        with self.assertRaises(gate.UISmoothnessGateError) as ctx:
            gate.validate_xcresult_summary(
                {
                    "result": "Failed",
                    "totalTestCount": 1,
                    "passedTests": 0,
                    "failedTests": 1,
                    "skippedTests": 0,
                    "testFailures": [{"testName": "testSmooth", "failureText": "Latest button missing"}],
                }
            )
        self.assertIn("Latest button missing", str(ctx.exception))


GOOD_PROBE = {
    "totalFrames": 2769,
    "streamingHitchTimeRatioMsPerSec": 6.18,
    "hitchTimeRatioMsPerSec": 16.11,
    "maxMainThreadStallMs": 75.8,
    "maxStreamingAnchorDriftPt": 0.0,
    "maxPrependAnchorDriftPt": 0.0,
    "unexpectedScrollReversals": 0,
}
GOOD_WATCH = {
    "frame_count": 4989,
    "flicker_count": 0,
    "scroll_jump_count": 0,
    "scroll_reversal_count": 0,
    "sustained_blank_count": 0,
    "active_frozen_run_count": 0,
    "max_active_frozen_ms": 0.0,
    "blank_frame_ratio": 0.0004,
}


class PassFailTests(unittest.TestCase):
    """Machine load never fails the gate; a defect in the app still does."""

    def violations(self, probe=None, watch=None, crashes=()):
        args = gate.build_parser().parse_args([])
        thresholds = {
            "max_anchor_drift_pt": args.max_anchor_drift_pt,
            "max_flicker_events": args.max_flicker_events,
            "max_scroll_jumps": args.max_scroll_jumps,
            "max_blank_frames": args.max_blank_frames,
        }
        return gate.collect_violations(
            dict(GOOD_PROBE, **(probe or {})), dict(GOOD_WATCH, **(watch or {})), list(crashes), thresholds
        )

    def assertFails(self, text, **kwargs):
        found = self.violations(**kwargs)
        self.assertEqual(len(found), 1, found)
        self.assertIn(text, found[0])

    def test_a_good_run_passes(self):
        self.assertEqual(self.violations(), [])

    def test_hitch_ratios_above_the_old_limits_and_long_stalls_pass(self):
        self.assertEqual(
            self.violations(
                probe={"streamingHitchTimeRatioMsPerSec": 63.97, "hitchTimeRatioMsPerSec": 82.1, "maxMainThreadStallMs": 900.0}
            ),
            [],
        )

    def test_frozen_frame_runs_and_few_frames_pass(self):
        self.assertEqual(
            self.violations(
                probe={"totalFrames": 12},
                watch={"frame_count": 20, "active_frozen_run_count": 2, "max_active_frozen_ms": 9683.3},
            ),
            [],
        )

    def test_load_numbers_are_logged_as_not_pass_fail(self):
        line = gate.load_information(
            dict(GOOD_PROBE, streamingHitchTimeRatioMsPerSec=11.05),
            dict(GOOD_WATCH, active_frozen_run_count=1, max_active_frozen_ms=9683.3),
        )
        self.assertIn("not pass/fail", line)
        self.assertIn("streamingHitch=11.05ms/s", line)
        self.assertIn("frozenRuns=1 (longest 9683ms)", line)

    def test_no_option_brings_the_load_limits_back(self):
        options = gate.build_parser().format_help()
        self.assertNotIn("hitch", options)
        self.assertNotIn("frozen", options)

    def test_the_hang_limit_leaves_room_for_a_slow_start_and_fits_the_merge_gates_ten_minutes(self):
        self.assertGreaterEqual(gate.UI_TEST_HANG_SECONDS, 400)
        self.assertLess(gate.UI_TEST_HANG_SECONDS, 600)

    def test_scroll_defects_fail(self):
        self.assertFails("scroll jump", watch={"scroll_jump_count": 1})
        self.assertFails("scroll reversal", watch={"scroll_reversal_count": 1})
        self.assertFails("unexpectedScrollReversals", probe={"unexpectedScrollReversals": 1})
        self.assertFails("maxStreamingAnchorDriftPt", probe={"maxStreamingAnchorDriftPt": 4.5})
        self.assertFails("maxPrependAnchorDriftPt", probe={"maxPrependAnchorDriftPt": 4.5})

    def test_flicker_and_blank_spans_fail(self):
        self.assertFails("flicker", watch={"flicker_count": 1})
        self.assertFails("sustained blank span", watch={"sustained_blank_count": 1})
        self.assertFails("blank_frame_ratio", watch={"blank_frame_ratio": 0.5})

    def test_recordings_through_the_real_analyzer(self):
        """The analyzer's own report, not a made-up one: a blank span and a scroll jump fail the
        gate, a frozen stretch doesn't."""
        video = _load_sim_watch_tests()
        canvas = video._make_striped_transcript_canvas(240, 1600)
        def at(y):
            return canvas[y : y + 480, :]
        moving = [at(100 + i * 4) for i in range(10)]
        after = [at(140 + i * 4) for i in range(1, 11)]
        recordings = {
            "frozen": moving + [at(140)] * 45 + after,
            "blank": moving + [canvas[:480] * 0] * 20 + after,
            "jump": [at(100 + i * 4) for i in range(15)] + [at(320 + i * 4) for i in range(15)],
        }
        found = {}
        for name, frames in recordings.items():
            with tempfile.TemporaryDirectory(prefix="gate-video-") as tmp:
                mp4 = Path(tmp) / "recording.mp4"
                video._encode_frames_to_mp4(frames, mp4, fps=30)
                report = video.load_sim_watch().analyze_video(mp4, Path(tmp), fps=30, frozen_threshold_s=1.0)
                if name == "frozen":
                    self.assertGreaterEqual(report["active_frozen_run_count"], 1)
                    self.assertIn("frozenRuns=1", gate.load_information(GOOD_PROBE, report))
                found[name] = " ".join(gate.validate_watch_report(report))
        self.assertEqual(found["frozen"], "")
        self.assertIn("sustained blank span", found["blank"])
        self.assertIn("scroll jump", found["jump"])

    def test_a_probe_or_recording_that_never_ran_fails(self):
        self.assertFails("probe recorded no frames", probe={"totalFrames": 0})
        self.assertFails("sim watch recorded no frames", watch={"frame_count": 0})

    def test_a_new_crash_report_of_the_app_fails(self):
        with tempfile.TemporaryDirectory() as tmp:
            original = gate.DIAGNOSTIC_REPORTS
            gate.DIAGNOSTIC_REPORTS = Path(tmp)
            try:
                started = time.time()
                mine, other = "737F4778-0000-4000-8000-000000000001", "471CC0D1-0000-4000-8000-000000000002"

                def report(name, bundle, body):
                    (Path(tmp) / name).write_text(json.dumps({"bundleID": bundle}) + "\n" + body)

                def crashes():
                    return gate.find_new_crash_reports("com.example.app", started, mine)

                def crashed_on(udid):
                    path = f"/Users/USER/Library/Developer/CoreSimulator/Devices/{udid}/data/App.app/App"
                    return json.dumps({"procPath": path}, indent=2)

                report("Other.ips", "com.example.other", crashed_on(mine))
                report("Elsewhere.ips", "com.example.app", crashed_on(other))
                self.assertEqual(self.violations(crashes=crashes()), [], "another app, or another tab's simulator")
                report("App.ips", "com.example.app", crashed_on(mine).replace("/", "\\/"))
                self.assertEqual([p.name for p in crashes()], ["App.ips"])
                self.assertFails("New crash report", crashes=crashes())
                (Path(tmp) / "App.ips").unlink()
                report("Unknown.ips", "com.example.app", "{}")
                self.assertFails("New crash report", crashes=crashes())
            finally:
                gate.DIAGNOSTIC_REPORTS = original


class StampTests(unittest.TestCase):
    def test_clean_commit_sha_stamp_roundtrip_and_invalidation(self):
        with tempfile.TemporaryDirectory() as tmp:
            cache_dir = Path(tmp) / "stamps"
            payload = gate.build_stamp_payload(
                git_head="abc123",
                ios_tree_sha="tree456",
                gate_script_sha="gate1",
                watch_script_sha="watch1",
                fixture_script_sha="fix1",
                xcode_version="Xcode 27.2",
                simulator_sdk="27.2",
                device="iPhone Duo",
                target_os="27.2",
                test_target="HermesUITests/CantripStreamingSmoothnessUITests",
                thresholds={"max_anchor_drift_pt": 2.0},
            )
            key = gate.compute_stamp_key(payload)
            now = time.time()
            gate.write_pass_stamp(cache_dir, key, payload, now, extra={"passed": 1})

            hit, age = gate.read_valid_stamp(cache_dir, key, payload, now + 120)
            self.assertIsNotNone(hit)
            self.assertAlmostEqual(age, 120.0, places=1)

            # Mutating any input (e.g. iOS tree SHA) changes key and misses cache
            changed_payload = dict(payload, ios_tree_sha="tree999")
            changed_key = gate.compute_stamp_key(changed_payload)
            self.assertNotEqual(changed_key, key)
            miss, _ = gate.read_valid_stamp(cache_dir, changed_key, changed_payload, now + 120)
            self.assertIsNone(miss)

            # Expired stamp (>24h TTL) is rejected
            expired_hit, expired_age = gate.read_valid_stamp(cache_dir, key, payload, now + gate.STAMP_TTL_SECONDS + 5)
            self.assertIsNone(expired_hit)
            self.assertIsNotNone(expired_age)


class SimulatorLeaseAndBuildFolderTests(unittest.TestCase):
    def test_cantrip_bin_that_is_not_runnable_stops_instead_of_picking_a_simulator(self):
        with tempfile.TemporaryDirectory() as tmp:
            missing = str(Path(tmp) / "no-such-cantrip")
            with self.assertRaises(gate.UISmoothnessGateError) as ctx:
                gate._find_cantrip_binary({"CANTRIP_BIN": missing})
            self.assertIn("no simulator can be leased", str(ctx.exception))

    def test_cantrip_bin_is_used_when_runnable(self):
        with tempfile.TemporaryDirectory() as tmp:
            fake = Path(tmp) / "Cantrip"
            fake.write_text("#!/bin/sh\nexit 0\n")
            fake.chmod(0o755)
            self.assertEqual(gate._find_cantrip_binary({"CANTRIP_BIN": str(fake)}), fake)

    def test_gate_cache_dir_gives_one_build_folder_for_every_run(self):
        with tempfile.TemporaryDirectory() as tmp:
            out_a, out_b = Path(tmp) / "run-a", Path(tmp) / "run-b"
            cache = Path(tmp) / "cache"
            env = {"CANTRIP_GATE_CACHE_DIR": str(cache)}
            self.assertEqual(gate.default_derived_data(out_a, env), cache / "ui-smoothness-DerivedData")
            self.assertEqual(gate.default_derived_data(out_a, env), gate.default_derived_data(out_b, env))
            # Without it (or with a relative path) each run builds in its own folder, as before.
            self.assertEqual(gate.default_derived_data(out_a, {}), out_a / "DerivedData")
            self.assertEqual(gate.default_derived_data(out_a, {"CANTRIP_GATE_CACHE_DIR": "relative"}), out_a / "DerivedData")

    def test_old_build_folders_are_pruned_and_their_reports_kept(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for name in ("20261217-010101", "20261218-010101", "20261219-010101"):
                (root / name / "DerivedData" / "Build").mkdir(parents=True)
                (root / name / "smoothness-probe.json").write_text("{}")
            (root / "stray-file").write_text("x")
            removed = gate.prune_artifact_builds(root, keep=2)
            self.assertEqual([p.parent.name for p in removed], ["20261217-010101"])
            self.assertFalse((root / "20261217-010101" / "DerivedData").exists())
            self.assertTrue((root / "20261217-010101" / "smoothness-probe.json").exists())
            self.assertTrue((root / "20261218-010101" / "DerivedData").exists())
            self.assertTrue((root / "20261219-010101" / "DerivedData").exists())
            self.assertEqual(gate.prune_artifact_builds(root / "missing"), [])


if __name__ == "__main__":
    unittest.main()
