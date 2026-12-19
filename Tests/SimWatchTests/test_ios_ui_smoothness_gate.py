"""Unit tests for Scripts/ios-ui-smoothness-gate.py (path scoping, xcresult validation, SHA stamps)."""
from __future__ import annotations

import importlib.util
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
                    "testFailures": [{"testName": "testSmooth", "failureText": "hitch > 10ms/s"}],
                }
            )
        self.assertIn("hitch > 10ms/s", str(ctx.exception))


class ThresholdAndStampTests(unittest.TestCase):
    def test_probe_and_watch_thresholds(self):
        good_probe = {
            "totalFrames": 240,
            "streamingHitchTimeRatioMsPerSec": 3.4,
            "hitchTimeRatioMsPerSec": 9.8,
            "maxStreamingAnchorDriftPt": 0.5,
            "maxPrependAnchorDriftPt": 0.0,
            "unexpectedScrollReversals": 0,
        }
        self.assertEqual(gate.validate_probe_metrics(good_probe), [])

        bad_probe = dict(
            good_probe,
            streamingHitchTimeRatioMsPerSec=14.2,
            hitchTimeRatioMsPerSec=65.5,
            maxStreamingAnchorDriftPt=4.5,
            unexpectedScrollReversals=2,
        )
        errs = gate.validate_probe_metrics(bad_probe)
        self.assertEqual(len(errs), 4)

        good_watch = {
            "frame_count": 300,
            "flicker_count": 0,
            "scroll_jump_count": 0,
            "scroll_reversal_count": 0,
            "sustained_blank_count": 0,
            "active_frozen_run_count": 0,
            "blank_frame_ratio": 0.0,
        }
        self.assertEqual(gate.validate_watch_report(good_watch), [])

        bad_watch = {
            "frame_count": 300,
            "flicker_count": 1,
            "scroll_jump_count": 2,
            "scroll_reversal_count": 0,
            "sustained_blank_count": 0,
            "active_frozen_run_count": 1,
            "blank_frame_ratio": 0.0,
        }
        w_errs = gate.validate_watch_report(bad_watch)
        self.assertEqual(len(w_errs), 3)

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
                thresholds={"max_hitch_ms_per_sec": 10.0},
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
