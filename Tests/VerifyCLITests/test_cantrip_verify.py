import base64
import importlib.machinery
import importlib.util
import json
from pathlib import Path
import struct
import tempfile
import types
import unittest
from unittest import mock


REPO_ROOT = Path(__file__).resolve().parents[2]
CLI_PATH = REPO_ROOT / "Scripts/cantrip-verify"


def _load_cli_module():
    import sys
    loader = importlib.machinery.SourceFileLoader("cantrip_verify", str(CLI_PATH))
    spec = importlib.util.spec_from_loader("cantrip_verify", loader)
    assert spec is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules["cantrip_verify"] = mod
    loader.exec_module(mod)
    return mod


cv = _load_cli_module()


def _make_png(width: int = 390, height: int = 844, pad: int = 2048) -> bytes:
    header = b"\x89PNG\r\n\x1a\n"
    ihdr_len = struct.pack(">I", 13)
    ihdr_data = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    ihdr_crc = struct.pack(">I", 0)
    return header + ihdr_len + b"IHDR" + ihdr_data + ihdr_crc + (b"\x00" * pad)


class TestCountTests(unittest.TestCase):
    def test_counts_xctest_and_vitest_output(self) -> None:
        counts = cv.parse_test_counts("\n".join([
            "Test Case '-[HermesTests.CantripSSETests testA]' passed (0.1 seconds).",
            "Test case 'CantripSSETests.testB()' failed on 'iPhone' (0.1 seconds)",
            "Test Case '-[HermesTests.CantripSSETests testC]' skipped (0.0 seconds).",
            "build\tstep\t2026Z  \x1b[32m✓\x1b[39m tests/mdns.test.ts \x1b[2m(\x1b[22m\x1b[2m23 tests\x1b[22m\x1b[2m | \x1b[22m\x1b[33m1 skipped\x1b[39m\x1b[2m)\x1b[22m 18ms",
            "build\tstep\t2026Z  ^[[32m✓^[[39m tests/qr.test.ts ^[[2m(^[[22m^[[2m3 tests^[[22m^[[2m)^[[22m^[[32m 3^[[2mms^[[22m^[[39m",
            " ❯ tests/bad.test.ts (4 tests | 1 failed) 5ms",
            "     ✓ a test inside tests/other.test.ts",
            "[launch-check] PASS: Release arm64 stack audit (14 SwiftUI view functions clean)",
        ]))
        self.assertEqual(counts["classes"], {
            "CantripSSETests": {"passed": 1, "failed": 1, "skipped": 1},
            "tests/mdns.test.ts": {"passed": 22, "failed": 0, "skipped": 1},
            "tests/qr.test.ts": {"passed": 3, "failed": 0, "skipped": 0},
            "tests/bad.test.ts": {"passed": 3, "failed": 1, "skipped": 0},
            "release-stack-audit": {"passed": 14, "failed": 0, "skipped": 0}})
        self.assertEqual(counts["passed"], ["CantripSSETests/testA"])
        self.assertEqual(cv.parse_test_counts("** TEST SUCCEEDED **"), {"classes": {}, "passed": []})

    def test_the_recorded_windows_suite_names_its_files_when_an_agent_runs_it(self) -> None:
        # vitest drops its per-file lines when it sees a coding agent, unless a reporter is named.
        agent = "\n Test Files  93 passed (93)\n      Tests  852 passed | 3 skipped (855)\n"
        self.assertEqual(cv.parse_test_counts(agent)["classes"], {}, "a total alone names no file")
        features = cv.load_feature_map(REPO_ROOT / "docs/feature-map.json")["features"]
        command = next(f for f in features if f["id"] == "windows-unified-host-client")["spec"]["command"]
        self.assertEqual(command[-2:], ["--", "--reporter=default"])


class CantripVerifyCLITests(unittest.TestCase):
    def test_real_feature_map_is_valid_and_covers_all_platforms(self) -> None:
        map_path = REPO_ROOT / "docs/feature-map.json"
        errors = cv.validate_feature_map(REPO_ROOT, map_path)
        self.assertEqual(errors, [])
        data = cv.load_feature_map(map_path)
        platforms = {f["platform"] for f in data["features"]}
        self.assertEqual(platforms, {"macos", "ios", "duo", "familiar", "watch", "windows"})

    def test_validate_rejects_missing_owner_path_and_bad_sim_device(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "docs").mkdir()
            (root / "Clients/App").mkdir(parents=True)
            bad = {
                "version": 1,
                "features": [
                    {
                        "id": "bad-feat",
                        "platform": "ios",
                        "title": "Bad",
                        "ownerPaths": ["Clients/App/Missing.swift"],
                        "navigation": "Open app",
                        "driver": "xcuitest",
                        "simDevice": "iPhone 17 Pro Max",
                        "spec": {"projectDir": "Clients/App", "project": "App.xcodeproj", "scheme": "App"},
                        "proof": {"assertions": ["ok"]},
                    }
                ],
            }
            p = root / "docs/feature-map.json"
            p.write_text(json.dumps(bad), encoding="utf-8")
            errors = cv.validate_feature_map(root, p)
            self.assertTrue(any("ownerPath does not exist" in e for e in errors), errors)
            self.assertTrue(any("valid simDevice" in e for e in errors), errors)

    def test_simulator_lease_always_releases_on_exception(self) -> None:
        calls: list[list[str]] = []

        def fake_runner(cmd, **_kwargs):
            calls.append(list(cmd))
            if "acquire" in cmd:
                return types.SimpleNamespace(returncode=0, stdout="11111111-2222-3333-4444-555555555555\n", stderr="")
            return types.SimpleNamespace(returncode=0, stdout="", stderr="")

        with self.assertRaises(RuntimeError):
            with cv.SimulatorLease("/bin/cantrip", "iPhone Duo", os_version="27.2", command_runner=fake_runner) as udid:
                self.assertEqual(udid, "11111111-2222-3333-4444-555555555555")
                raise RuntimeError("boom inside test")

        self.assertEqual(
            calls,
            [
                ["/bin/cantrip", "sim", "acquire", "--device", "iPhone Duo", "--os", "27.2"],
                ["/bin/cantrip", "sim", "release"],
            ],
        )

    def test_guard_blocks_forbidden_simctl_subcommands(self) -> None:
        for verb in ("create", "clone", "delete", "erase"):
            with self.assertRaises(RuntimeError):
                cv._guard_simctl_cmd(["xcrun", "simctl", verb, "some-udid"])
        cv._guard_simctl_cmd(["xcrun", "simctl", "bootstatus", "UDID", "-b"])
        cv._guard_simctl_cmd(["xcrun", "simctl", "io", "UDID", "screenshot", "/tmp/a.png"])

    def test_encode_watch_qa_payload_round_trip(self) -> None:
        b64 = cv.encode_watch_qa_payload({"faceMode": True, "duplexLive": True, "phase": "speaking"})
        decoded = json.loads(base64.b64decode(b64).decode("utf-8"))
        self.assertTrue(decoded["faceMode"])
        self.assertEqual(decoded["phase"], "speaking")
        self.assertEqual(len(base64.b64decode(decoded["privateKeyRaw"])), 32)

    def test_the_xcode_project_is_regenerated_even_when_its_folder_exists(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            project = Path(tmp)
            (project / "App.xcodeproj").mkdir()
            (project / "project.yml").write_text("name: App\n", encoding="utf-8")
            ran: list[list[str]] = []

            def runner(cmd, **kwargs):
                ran.append(cmd)
                return types.SimpleNamespace(returncode=0, stdout="", stderr="")

            cv._ensure_xcodeproj(project, "App.xcodeproj", False, [], runner)
            self.assertEqual(ran, [["xcodegen", "generate"]])

    def test_sim_launch_driver_leases_captures_and_releases(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            proj_dir = root / "Clients/CantripIOS"
            proj_dir.mkdir(parents=True)
            (proj_dir / "Hermes.xcodeproj").mkdir()
            (proj_dir / "Dummy.swift").write_text("// ok\n", encoding="utf-8")
            (root / "docs").mkdir()
            out_dir = root / "out"

            feat_map = {
                "version": 1,
                "features": [
                    {
                        "id": "watch-smoke",
                        "platform": "watch",
                        "title": "Watch Smoke",
                        "ownerPaths": ["Clients/CantripIOS/Dummy.swift"],
                        "navigation": "Open Watch app",
                        "driver": "sim-launch",
                        "simDevice": "Apple Watch",
                        "spec": {
                            "projectDir": "Clients/CantripIOS",
                            "project": "Hermes.xcodeproj",
                            "scheme": "CantripWatch",
                            "sdk": "watchsimulator",
                            "appProduct": "CantripWatch.app",
                            "bundleID": "com.example.watch",
                            "watchQA": {"faceMode": True, "phase": "ready"},
                            "settleSeconds": 0,
                        },
                        "proof": {"screenshot": True, "minWidth": 150, "minHeight": 180, "assertions": ["renders"]},
                    }
                ],
            }
            map_path = root / "docs/feature-map.json"
            map_path.write_text(json.dumps(feat_map), encoding="utf-8")

            seen_cmds: list[list[str]] = []
            seen_watch_qa: list[str] = []

            def fake_runner(cmd, **kwargs):
                seen_cmds.append(list(cmd))
                env = kwargs.get("env") or {}
                if "SIMCTL_CHILD_CANTRIP_WATCH_QA" in env:
                    seen_watch_qa.append(env["SIMCTL_CHILD_CANTRIP_WATCH_QA"])
                if len(cmd) >= 3 and cmd[1:3] == ["sim", "acquire"]:
                    return types.SimpleNamespace(returncode=0, stdout="AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE\n", stderr="")
                if cmd[0] == "xcodebuild":
                    dd_idx = cmd.index("-derivedDataPath") + 1
                    app_path = Path(cmd[dd_idx]) / "Build/Products/Debug-watchsimulator/CantripWatch.app"
                    app_path.mkdir(parents=True, exist_ok=True)
                    return types.SimpleNamespace(returncode=0, stdout="BUILD SUCCEEDED", stderr="")
                if len(cmd) >= 5 and cmd[1:3] == ["simctl", "io"] and cmd[4] == "screenshot":
                    Path(cmd[-1]).write_bytes(_make_png(208, 251, pad=2048))
                return types.SimpleNamespace(returncode=0, stdout="", stderr="")

            report = cv.run_feature(
                repo_root=root,
                map_path=map_path,
                feature_id="watch-smoke",
                out_dir=out_dir,
                dry_run=False,
                cantrip_bin="/fake/Cantrip",
                runner=fake_runner,
            )
            self.assertTrue(report.ok, report.error)
            self.assertEqual(report.udid, "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")
            self.assertEqual(report.screenshotSize, [208, 251])
            self.assertTrue(seen_watch_qa, "WatchQA env should be injected on launch")
            self.assertEqual(seen_cmds[0], ["/fake/Cantrip", "sim", "acquire", "--device", "Apple Watch"])
            self.assertEqual(seen_cmds[-1], ["/fake/Cantrip", "sim", "release"])
            report_file = out_dir / "watch-smoke-report.json"
            self.assertTrue(report_file.exists())
            saved = json.loads(report_file.read_text(encoding="utf-8"))
            self.assertTrue(saved["ok"])

    def _pose_map(self, root: Path, **changes) -> list[str]:
        (root / "docs").mkdir(exist_ok=True)
        (root / "Clients/App").mkdir(parents=True, exist_ok=True)
        (root / "Clients/App/A.swift").write_text("// ok\n", encoding="utf-8")
        spec = {"projectDir": "Clients/App", "project": "App.xcodeproj", "scheme": "App", "pose": changes.pop("pose", "unfolded")}
        feature = {"id": "f", "platform": "familiar", "title": "F", "ownerPaths": ["Clients/App/A.swift"], "navigation": "Open",
                   "driver": "xcuitest", "simDevice": "iPhone Duo", "spec": spec, "proof": {"assertions": ["ok"]}, **changes}
        path = root / "docs/feature-map.json"
        path.write_text(json.dumps({"version": 1, "features": [feature]}), encoding="utf-8")
        return [e for e in cv.validate_feature_map(root, path) if "pose" in e]

    def test_a_pose_needs_a_duo_and_a_known_name(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            self.assertEqual(self._pose_map(Path(tmp)), [])
            self.assertTrue(self._pose_map(Path(tmp), simDevice="iPhone"))
            self.assertTrue(self._pose_map(Path(tmp), pose="tented"))

    def test_the_hinge_helpers_detached_child_is_stopped_before_and_after_a_run(self) -> None:
        calls: list[list[str]] = []

        def fake_runner(cmd, **_):
            calls.append(cmd[1:])
            return types.SimpleNamespace(returncode=0, stdout='{"hingeAngle": 180}', stderr="")

        process = mock.Mock(**{"poll.return_value": None})
        with mock.patch.dict(cv.os.environ, {"CANTRIP_SERVE_SIM": "serve-sim"}), \
                mock.patch.object(cv.subprocess, "Popen", side_effect=lambda *_a, **_k: calls.append(["start"]) or process), \
                mock.patch.object(cv.time, "sleep"):
            with cv.DuoPose("UDID", "unfolded", fake_runner):
                self.assertLess(calls.index(["--kill", "UDID"]), calls.index(["start"]))
        self.assertEqual(calls[-1], ["--kill", "UDID"])
        process.terminate.assert_called_once()

    def test_a_hinge_helper_that_gives_up_is_started_again(self) -> None:
        started: list[int] = []

        def fake_runner(cmd, **_):
            ready = len(started) > 1
            return types.SimpleNamespace(returncode=0 if ready else 1, stdout='{"hingeAngle": 0}', stderr="")

        with mock.patch.dict(cv.os.environ, {"CANTRIP_SERVE_SIM": "serve-sim"}), \
                mock.patch.object(cv.subprocess, "Popen", side_effect=lambda *_a, **_k: started.append(1) or mock.Mock(**{"poll.return_value": 1})), \
                mock.patch.object(cv.time, "sleep"):
            with cv.DuoPose("UDID", "folded", fake_runner):
                self.assertEqual(len(started), 2)

    def test_a_pose_that_never_takes_is_an_error(self) -> None:
        def stuck(cmd, **_):
            return types.SimpleNamespace(returncode=0, stdout='{"hingeAngle": 0}', stderr="")

        with mock.patch.dict(cv.os.environ, {"CANTRIP_SERVE_SIM": "serve-sim"}), \
                mock.patch.object(cv.subprocess, "Popen", return_value=mock.Mock(**{"poll.return_value": None})), \
                mock.patch.object(cv.time, "sleep"):
            with self.assertRaisesRegex(RuntimeError, "Could not move the Duo to unfolded"):
                cv.DuoPose("UDID", "unfolded", stuck).__enter__()

    def test_a_launch_run_holds_the_duos_pose_from_install_to_screenshot(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "App/App.xcodeproj").mkdir(parents=True)
            app = root / ".cache/Cantrip/verify-dd/App-iphonesimulator/Build/Products/Debug-iphonesimulator/App.app"
            app.mkdir(parents=True)
            steps: list[str] = []

            class Pose:
                def __init__(self, udid, pose, runner):
                    self.pose = pose

                def __enter__(self):
                    steps.append(self.pose)

                def __exit__(self, *_):
                    steps.append("released")

            def fake_runner(cmd, **_):
                if "screenshot" in cmd:
                    Path(cmd[-1]).write_bytes(_make_png())
                steps.extend(s for s in ("install", "launch", "screenshot") if s in cmd)
                return types.SimpleNamespace(returncode=0, stdout="AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE\n", stderr="")

            feat = {"id": "duo", "simDevice": "iPhone Duo", "spec": {
                "projectDir": "App", "project": "App.xcodeproj", "scheme": "App", "sdk": "iphonesimulator",
                "appProduct": "App.app", "bundleID": "com.example.app", "pose": "unfolded", "settleSeconds": 0}}
            with mock.patch.object(cv, "DuoPose", Pose), mock.patch.object(cv.Path, "home", return_value=root):
                cv._run_sim_launch(root, feat, "cantrip", root / "out", False, fake_runner)
            self.assertEqual(steps, ["unfolded", "install", "launch", "screenshot", "released"])

    def test_ui_test_screenshots_are_exported_by_name_and_failures_left_out(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)

            def fake_runner(cmd, **_kwargs):
                raw = Path(cmd[cmd.index("--output-path") + 1])
                for name in ("a.png", "b.png", "c.txt"):
                    (raw / name).write_bytes(_make_png())
                shot = "_0_21D12D9C-E264-47A8-9E65-66CCAC01B358.png"
                (raw / "manifest.json").write_text(json.dumps([{"attachments": [
                    {"exportedFileName": "a.png", "suggestedHumanReadableName": "recipe" + shot},
                    {"exportedFileName": "b.png", "suggestedHumanReadableName": "crash" + shot, "isAssociatedWithFailure": True},
                    {"exportedFileName": "c.txt", "suggestedHumanReadableName": "tree.txt"}]}]), encoding="utf-8")
                return types.SimpleNamespace(returncode=0, stdout="", stderr="")

            shots = cv._export_attachments(out / "x.xcresult", out, "voice", fake_runner)
            self.assertEqual([Path(shot["path"]).name for shot in shots], ["voice-recipe.png"])
            self.assertEqual((shots[0]["width"], shots[0]["ok"]), (390, True))
            self.assertFalse((out / "voice-crash.png").exists())

    def test_the_paired_host_gets_a_scratch_home_and_is_stopped(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            fixture = cv.HostFixture(Path(tmp), "SomeHost", lambda *_a, **_k: types.SimpleNamespace(returncode=1, stdout="boom", stderr=""))
            self.assertNotEqual(fixture.home, Path.home())
            with self.assertRaises(RuntimeError):
                fixture.__enter__()
            fixture.__exit__(None, None, None)
            self.assertFalse(fixture.home.exists())

    def test_dry_run_plans_pool_acquire_and_release_without_running(self) -> None:
        report = cv.run_feature(
            repo_root=REPO_ROOT,
            map_path=REPO_ROOT / "docs/feature-map.json",
            feature_id="watch-mascot-face",
            out_dir=Path(tempfile.gettempdir()) / "cantrip-verify-dry-run-test",
            dry_run=True,
        )
        self.assertTrue(report.ok)
        assert report.dryRunCommands is not None
        self.assertTrue(any("acquire" in c for c in report.dryRunCommands))
        self.assertTrue(any("release" in c for c in report.dryRunCommands))


if __name__ == "__main__":
    unittest.main()
