"""Unit and CLI tests for Scripts/ios-release-launch-check.py pass-stamp caching."""
from __future__ import annotations

import importlib.machinery
import importlib.util
import json
import os
import plistlib
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
LAUNCH_CHECK_SCRIPT = REPO_ROOT / "Scripts/ios-release-launch-check.py"


def _load_launch_check_module():
    loader = importlib.machinery.SourceFileLoader(
        "ios_release_launch_check_mod", str(LAUNCH_CHECK_SCRIPT)
    )
    spec = importlib.util.spec_from_loader("ios_release_launch_check_mod", loader)
    assert spec is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    loader.exec_module(mod)
    return mod


lc = _load_launch_check_module()


def _git(cwd: Path, *args: str) -> str:
    env = os.environ.copy()
    env.update(
        {
            "GIT_AUTHOR_NAME": "Test Author",
            "GIT_AUTHOR_EMAIL": "test@example.com",
            "GIT_COMMITTER_NAME": "Test Author",
            "GIT_COMMITTER_EMAIL": "test@example.com",
        }
    )
    proc = subprocess.run(
        ["git", *args],
        cwd=cwd,
        env=env,
        capture_output=True,
        text=True,
        check=True,
    )
    return proc.stdout.strip()


def _init_repo(root: Path) -> str:
    root.mkdir(parents=True, exist_ok=True)
    _git(root, "init")
    (root / ".gitignore").write_text("*.xcodeproj\n", encoding="utf-8")
    proj_dir = root / "Clients/CantripIOS"
    proj_dir.mkdir(parents=True, exist_ok=True)
    (proj_dir / "App.swift").write_text("struct App {}\n", encoding="utf-8")
    _git(root, "add", ".")
    _git(root, "commit", "-m", "initial commit")
    # Generated .xcodeproj is git-ignored just like xcodegen output in Cantrip.
    (proj_dir / "Hermes.xcodeproj").mkdir(parents=True, exist_ok=True)
    return _git(root, "rev-parse", "HEAD")


def _make_fake_run_cmd(
    xcode_version: str = "Xcode 27.1\nBuild version 27A9275",
    sim_sdk: str = "27.1",
):
    """Runs real git commands while stubbing xcodebuild -version and xcrun sdk version."""

    def _run(cmd, *args, **kwargs):
        if cmd[:2] == ["xcodebuild", "-version"]:
            return subprocess.CompletedProcess(cmd, 0, stdout=xcode_version + "\n", stderr="")
        if cmd[:4] == ["xcrun", "--sdk", "iphonesimulator", "--show-sdk-version"]:
            return subprocess.CompletedProcess(cmd, 0, stdout=sim_sdk + "\n", stderr="")
        return subprocess.run(cmd, *args, **kwargs)

    return _run


def _write_executable(path: Path, content: str) -> None:
    path.write_text(content, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


def _create_fake_xcarchive(archive_path: Path, bundle_id: str = "com.example.hermes") -> None:
    app = archive_path / "Products/Applications/Hermes.app"
    app.mkdir(parents=True, exist_ok=True)
    (app / "Info.plist").write_bytes(
        plistlib.dumps(
            {
                "CFBundleIdentifier": bundle_id,
                "CFBundleExecutable": "Hermes",
            }
        )
    )
    (app / "Hermes").write_bytes(b"\x00\x00\x00\x00")
    dwarf_dir = archive_path / "dSYMs/Hermes.app.dSYM/Contents/Resources/DWARF"
    dwarf_dir.mkdir(parents=True, exist_ok=True)
    (dwarf_dir / "Hermes").write_bytes(b"\x00\x00\x00\x00")


class PassStampCacheTests(unittest.TestCase):
    def test_resolve_cache_dir_precedence(self) -> None:
        env_default = {"HOME": "/tmp/fake-home"}
        self.assertEqual(
            lc.resolve_cache_dir("", env=env_default),
            Path("/tmp/fake-home/.cache/cantrip/launch-check-stamps"),
        )
        env_custom = {
            "HOME": "/tmp/fake-home",
            "CANTRIP_LAUNCH_CHECK_CACHE_DIR": "~/custom-stamps",
        }
        self.assertEqual(
            lc.resolve_cache_dir("", env=env_custom),
            Path("/tmp/fake-home/custom-stamps"),
        )
        self.assertEqual(
            lc.resolve_cache_dir("/tmp/explicit-stamps", env=env_custom),
            Path("/tmp/explicit-stamps"),
        )

    def test_clean_write_then_hit_across_detached_checkout_and_runs_audit_archive(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            local_repo = root / "local-repo"
            head_sha = _init_repo(local_repo)
            runner_repo = root / "runner-checkout"
            _git(root, "clone", str(local_repo), str(runner_repo))
            _git(runner_repo, "checkout", "--detach", head_sha)
            (runner_repo / "Clients/CantripIOS/Hermes.xcodeproj").mkdir(parents=True, exist_ok=True)

            cache_dir = root / "stamps"
            clock = [1_765_350_000.0]
            sim_calls: list[dict] = []
            audit_calls: list[Path] = []
            logs: list[str] = []

            def fake_sim(**kwargs):
                sim_calls.append(kwargs)
                return kwargs["device"], kwargs["target_os"]

            def fake_audit(archive_path: Path, env: dict[str, str]) -> None:
                audit_calls.append(archive_path)

            # 1. Local pre-push clean run (invoked from repo root via --cwd, no --audit-archive).
            r1 = lc.run_launch_check(
                cwd=local_repo / "Clients/CantripIOS",
                project="Hermes.xcodeproj",
                scheme="Hermes",
                bundle_id="com.example.hermes",
                configuration="Release",
                device="iPhone Duo",
                cache_dir=cache_dir,
                now=lambda: clock[0],
                run_cmd=_make_fake_run_cmd(),
                audit_archive_fn=fake_audit,
                simulator_runner=fake_sim,
                say=logs.append,
            )
            self.assertFalse(r1.cached)
            self.assertTrue(r1.stamp_written)
            self.assertFalse(r1.audited_archive)
            self.assertEqual(len(sim_calls), 1)
            self.assertEqual(len(audit_calls), 0)
            self.assertEqual(len(list(cache_dir.glob("*.json"))), 1)

            # 2. CI runner detached checkout at the same SHA 3m 25s later WITH --audit-archive.
            clock[0] += 205.0
            logs.clear()
            archive_path = root / "Hermes.xcarchive"
            r2 = lc.run_launch_check(
                cwd=runner_repo / "Clients/CantripIOS",
                project="Hermes.xcodeproj",
                scheme="Hermes",
                bundle_id="com.example.hermes",
                configuration="Release",
                device="iPhone Duo",
                audit_archive=archive_path,
                cache_dir=cache_dir,
                now=lambda: clock[0],
                run_cmd=_make_fake_run_cmd(),
                audit_archive_fn=fake_audit,
                simulator_runner=fake_sim,
                say=logs.append,
            )
            self.assertTrue(r2.cached)
            self.assertFalse(r2.stamp_written)
            self.assertTrue(r2.audited_archive)
            self.assertEqual(r2.stamp_key, r1.stamp_key)
            self.assertEqual(len(sim_calls), 1, "Simulator build+boot must be skipped on cache hit")
            self.assertEqual(audit_calls, [archive_path], "--audit-archive MUST execute on cache hit")
            hit_log = "\n".join(logs)
            self.assertIn(head_sha[:8], hit_log)
            self.assertIn("3m 25s", hit_log)

    def test_audit_archive_failure_still_fails_on_cache_hit(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            repo = root / "repo"
            _init_repo(repo)
            cache_dir = root / "stamps"
            sim_calls = []
            audit_calls = []

            def fake_sim(**kwargs):
                sim_calls.append(kwargs)
                return kwargs["device"], kwargs["target_os"]

            # Populate valid stamp.
            lc.run_launch_check(
                cwd=repo / "Clients/CantripIOS",
                project="Hermes.xcodeproj",
                scheme="Hermes",
                bundle_id="com.example.hermes",
                device="iPhone Duo",
                cache_dir=cache_dir,
                now=lambda: 1_765_350_000.0,
                run_cmd=_make_fake_run_cmd(),
                simulator_runner=fake_sim,
                say=lambda _: None,
            )
            self.assertEqual(len(sim_calls), 1)

            def failing_audit(archive_path: Path, env: dict[str, str]) -> None:
                audit_calls.append(archive_path)
                raise lc.LaunchCheckError("boom: ___chkstk_darwin detected")

            with self.assertRaisesRegex(lc.LaunchCheckError, "___chkstk_darwin"):
                lc.run_launch_check(
                    cwd=repo / "Clients/CantripIOS",
                    project="Hermes.xcodeproj",
                    scheme="Hermes",
                    bundle_id="com.example.hermes",
                    device="iPhone Duo",
                    audit_archive=root / "Bad.xcarchive",
                    cache_dir=cache_dir,
                    now=lambda: 1_765_350_060.0,
                    run_cmd=_make_fake_run_cmd(),
                    audit_archive_fn=failing_audit,
                    simulator_runner=fake_sim,
                    say=lambda _: None,
                )
            self.assertEqual(len(audit_calls), 1)
            self.assertEqual(len(sim_calls), 1)

    def test_dirty_working_tree_never_reads_or_writes_stamps(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            repo = root / "repo"
            _init_repo(repo)
            populated_cache = root / "populated-stamps"
            sim_calls = []

            def fake_sim(**kwargs):
                sim_calls.append(kwargs)
                return kwargs["device"], kwargs["target_os"]

            # Seed a clean stamp first.
            lc.run_launch_check(
                cwd=repo / "Clients/CantripIOS",
                project="Hermes.xcodeproj",
                scheme="Hermes",
                bundle_id="com.example.hermes",
                device="iPhone Duo",
                cache_dir=populated_cache,
                now=lambda: 1_765_350_000.0,
                run_cmd=_make_fake_run_cmd(),
                simulator_runner=fake_sim,
                say=lambda _: None,
            )
            self.assertEqual(len(sim_calls), 1)

            # Case 1: Modified tracked file -> must NOT read populated stamp and NOT write to empty cache.
            app_swift = repo / "Clients/CantripIOS/App.swift"
            app_swift.write_text("struct App { let dirty = true }\n", encoding="utf-8")
            dirty_cache = root / "dirty-cache-modified"
            r_mod_read = lc.run_launch_check(
                cwd=repo / "Clients/CantripIOS",
                project="Hermes.xcodeproj",
                scheme="Hermes",
                bundle_id="com.example.hermes",
                device="iPhone Duo",
                cache_dir=populated_cache,
                now=lambda: 1_765_350_010.0,
                run_cmd=_make_fake_run_cmd(),
                simulator_runner=fake_sim,
                say=lambda _: None,
            )
            self.assertFalse(r_mod_read.cached)
            self.assertFalse(r_mod_read.stamp_written)
            self.assertEqual(len(sim_calls), 2)

            r_mod_write = lc.run_launch_check(
                cwd=repo / "Clients/CantripIOS",
                project="Hermes.xcodeproj",
                scheme="Hermes",
                bundle_id="com.example.hermes",
                device="iPhone Duo",
                cache_dir=dirty_cache,
                now=lambda: 1_765_350_020.0,
                run_cmd=_make_fake_run_cmd(),
                simulator_runner=fake_sim,
                say=lambda _: None,
            )
            self.assertFalse(r_mod_write.cached)
            self.assertFalse(r_mod_write.stamp_written)
            self.assertFalse(dirty_cache.exists(), "Dirty tree must never create or write stamp cache")

            # Case 2: Staged change -> still dirty.
            _git(repo, "add", "Clients/CantripIOS/App.swift")
            r_staged = lc.run_launch_check(
                cwd=repo / "Clients/CantripIOS",
                project="Hermes.xcodeproj",
                scheme="Hermes",
                bundle_id="com.example.hermes",
                device="iPhone Duo",
                cache_dir=populated_cache,
                now=lambda: 1_765_350_030.0,
                run_cmd=_make_fake_run_cmd(),
                simulator_runner=fake_sim,
                say=lambda _: None,
            )
            self.assertFalse(r_staged.cached)
            self.assertFalse(r_staged.stamp_written)
            _git(repo, "reset", "--hard", "HEAD")

            # Case 3: Untracked non-ignored file -> still dirty.
            untracked = repo / "Clients/CantripIOS/Untracked.swift"
            untracked.write_text("// untracked\n", encoding="utf-8")
            r_untracked = lc.run_launch_check(
                cwd=repo / "Clients/CantripIOS",
                project="Hermes.xcodeproj",
                scheme="Hermes",
                bundle_id="com.example.hermes",
                device="iPhone Duo",
                cache_dir=populated_cache,
                now=lambda: 1_765_350_040.0,
                run_cmd=_make_fake_run_cmd(),
                simulator_runner=fake_sim,
                say=lambda _: None,
            )
            self.assertFalse(r_untracked.cached)
            self.assertFalse(r_untracked.stamp_written)
            untracked.unlink()

            # Case 4: Tree dirtied mid-build -> must NOT write stamp after build finishes.
            mid_cache = root / "mid-dirty-cache"

            def dirtying_sim(**kwargs):
                untracked.write_text("// edited mid-build\n", encoding="utf-8")
                return kwargs["device"], kwargs["target_os"]

            r_mid = lc.run_launch_check(
                cwd=repo / "Clients/CantripIOS",
                project="Hermes.xcodeproj",
                scheme="Hermes",
                bundle_id="com.example.hermes",
                device="iPhone Duo",
                cache_dir=mid_cache,
                now=lambda: 1_765_350_050.0,
                run_cmd=_make_fake_run_cmd(),
                simulator_runner=dirtying_sim,
                say=lambda _: None,
            )
            self.assertFalse(r_mid.cached)
            self.assertFalse(r_mid.stamp_written)
            self.assertFalse(mid_cache.exists())

    def test_outside_git_repo_and_out_of_repo_project_never_read_or_write_stamps(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            non_git = root / "not-a-repo"
            non_git.mkdir()
            cache_dir = root / "stamps"
            sim_calls = []

            def fake_sim(**kwargs):
                sim_calls.append(kwargs)
                return kwargs["device"], kwargs["target_os"]

            r = lc.run_launch_check(
                cwd=non_git,
                project="Hermes.xcodeproj",
                scheme="Hermes",
                bundle_id="com.example.hermes",
                cache_dir=cache_dir,
                now=lambda: 1_765_350_000.0,
                run_cmd=_make_fake_run_cmd(),
                simulator_runner=fake_sim,
                say=lambda _: None,
            )
            self.assertFalse(r.cached)
            self.assertFalse(r.stamp_written)
            self.assertIsNone(r.git_head)
            self.assertEqual(len(sim_calls), 1)
            self.assertFalse(cache_dir.exists())

            # Inside a clean git repo, but --project resolves outside the repo root -> never cached.
            repo = root / "repo"
            _init_repo(repo)
            outside_proj = root / "external/Other.xcodeproj"
            outside_proj.mkdir(parents=True)
            r_out = lc.run_launch_check(
                cwd=repo / "Clients/CantripIOS",
                project=str(outside_proj),
                scheme="Other",
                bundle_id="com.example.other",
                cache_dir=cache_dir,
                now=lambda: 1_765_350_010.0,
                run_cmd=_make_fake_run_cmd(),
                simulator_runner=fake_sim,
                say=lambda _: None,
            )
            self.assertFalse(r_out.cached)
            self.assertFalse(r_out.stamp_written)
            self.assertEqual(len(sim_calls), 2)
            self.assertFalse(cache_dir.exists())

    def test_key_mismatch_misses_for_sha_scheme_project_config_bundle_device_os_xcode_flags_and_script(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            repo = root / "repo"
            _init_repo(repo)
            cache_dir = root / "stamps"
            script_copy = root / "script-copy.py"
            shutil.copy2(LAUNCH_CHECK_SCRIPT, script_copy)
            sim_calls = []

            def fake_sim(**kwargs):
                sim_calls.append(kwargs)
                return kwargs["device"], kwargs["target_os"]

            base_kwargs = dict(
                cwd=repo / "Clients/CantripIOS",
                project="Hermes.xcodeproj",
                scheme="Hermes",
                bundle_id="com.example.hermes",
                configuration="Release",
                stay_alive=6.0,
                device="iPhone Duo",
                target_os="27.1",
                launch_args=(),
                cache_dir=cache_dir,
                script_path=script_copy,
                now=lambda: 1_765_350_000.0,
                run_cmd=_make_fake_run_cmd("Xcode 27.1\nBuild version 27A9275", "27.1"),
                simulator_runner=fake_sim,
                say=lambda _: None,
            )

            # Seed baseline stamp and verify baseline hits.
            r0 = lc.run_launch_check(**base_kwargs)
            self.assertFalse(r0.cached)
            self.assertTrue(r0.stamp_written)
            r0_hit = lc.run_launch_check(**base_kwargs)
            self.assertTrue(r0_hit.cached)
            self.assertEqual(len(sim_calls), 1)

            # Every single key dimension change must miss:
            mutations = [
                ("scheme", {"scheme": "CantripFamiliar"}),
                ("project", {"project": "Other.xcodeproj"}),
                ("configuration", {"configuration": "Debug"}),
                ("bundle_id", {"bundle_id": "com.example.other"}),
                ("device", {"device": "iPhone"}),
                ("target_os", {"target_os": "26.2"}),
                ("stay_alive", {"stay_alive": 12.0}),
                ("launch_args", {"launch_args": ("-CantripUITestLandscape",)}),
                (
                    "xcode_version",
                    {"run_cmd": _make_fake_run_cmd("Xcode 27.2\nBuild version 27B100", "27.1")},
                ),
                (
                    "simulator_sdk",
                    {"run_cmd": _make_fake_run_cmd("Xcode 27.1\nBuild version 27A9275", "27.2")},
                ),
            ]
            expected_runs = 1
            for label, override in mutations:
                kwargs = dict(base_kwargs, **override)
                res = lc.run_launch_check(**kwargs)
                expected_runs += 1
                self.assertFalse(res.cached, f"Expected cache miss when changing {label}")
                self.assertNotEqual(res.stamp_key, r0.stamp_key, f"Key must change for {label}")
                self.assertEqual(len(sim_calls), expected_runs)

            # Script content hash change must miss.
            script_copy.write_text(
                script_copy.read_text(encoding="utf-8") + "\n# modified\n",
                encoding="utf-8",
            )
            res_script = lc.run_launch_check(**base_kwargs)
            expected_runs += 1
            self.assertFalse(res_script.cached, "Expected cache miss when script contents change")
            self.assertNotEqual(res_script.stamp_key, r0.stamp_key)
            self.assertEqual(len(sim_calls), expected_runs)

            # Restore script hash (matches r0), then create a new commit SHA -> must miss.
            shutil.copy2(LAUNCH_CHECK_SCRIPT, script_copy)
            (repo / "Clients/CantripIOS/App.swift").write_text("struct App { let v = 2 }\n", encoding="utf-8")
            _git(repo, "add", ".")
            _git(repo, "commit", "-m", "second commit")
            res_sha = lc.run_launch_check(**base_kwargs)
            expected_runs += 1
            self.assertFalse(res_sha.cached, "Expected cache miss when git HEAD SHA changes")
            self.assertNotEqual(res_sha.stamp_key, r0.stamp_key)
            self.assertEqual(len(sim_calls), expected_runs)

    def test_device_fallback_does_not_stamp_requested_duo_device(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            repo = root / "repo"
            _init_repo(repo)
            cache_dir = root / "stamps"
            calls = []

            def fallback_sim(**kwargs):
                calls.append(kwargs["device"])
                # Simulate Duo unavailable -> fell back to plain iPhone.
                return "iPhone", ""

            r1 = lc.run_launch_check(
                cwd=repo / "Clients/CantripIOS",
                project="Hermes.xcodeproj",
                scheme="Hermes",
                bundle_id="com.example.hermes",
                device="iPhone Duo",
                cache_dir=cache_dir,
                now=lambda: 1_765_350_000.0,
                run_cmd=_make_fake_run_cmd(),
                simulator_runner=fallback_sim,
                say=lambda _: None,
            )
            self.assertFalse(r1.cached)
            self.assertTrue(r1.stamp_written)
            self.assertEqual(r1.resolved_device, "iPhone")

            # A subsequent request for iPhone Duo must NOT falsely hit the fallback iPhone stamp.
            r2 = lc.run_launch_check(
                cwd=repo / "Clients/CantripIOS",
                project="Hermes.xcodeproj",
                scheme="Hermes",
                bundle_id="com.example.hermes",
                device="iPhone Duo",
                cache_dir=cache_dir,
                now=lambda: 1_765_350_060.0,
                run_cmd=_make_fake_run_cmd(),
                simulator_runner=fallback_sim,
                say=lambda _: None,
            )
            self.assertFalse(r2.cached)
            self.assertEqual(len(calls), 2)

            # A request for plain iPhone DOES hit the stamp written by the fallback run.
            r3 = lc.run_launch_check(
                cwd=repo / "Clients/CantripIOS",
                project="Hermes.xcodeproj",
                scheme="Hermes",
                bundle_id="com.example.hermes",
                device="iPhone",
                cache_dir=cache_dir,
                now=lambda: 1_765_350_120.0,
                run_cmd=_make_fake_run_cmd(),
                simulator_runner=fallback_sim,
                say=lambda _: None,
            )
            self.assertTrue(r3.cached)
            self.assertEqual(len(calls), 2)

    def test_no_cache_and_force_bypass_flags(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            repo = root / "repo"
            _init_repo(repo)
            cache_dir = root / "stamps"
            empty_cache = root / "empty-stamps"
            clock = [1_765_350_000.0]
            sim_calls = []

            def fake_sim(**kwargs):
                sim_calls.append(kwargs)
                return kwargs["device"], kwargs["target_os"]

            common = dict(
                cwd=repo / "Clients/CantripIOS",
                project="Hermes.xcodeproj",
                scheme="Hermes",
                bundle_id="com.example.hermes",
                device="iPhone Duo",
                now=lambda: clock[0],
                run_cmd=_make_fake_run_cmd(),
                simulator_runner=fake_sim,
                say=lambda _: None,
            )

            # --no-cache on empty cache: neither reads nor writes.
            r_nc_empty = lc.run_launch_check(cache_dir=empty_cache, no_cache=True, **common)
            self.assertFalse(r_nc_empty.cached)
            self.assertFalse(r_nc_empty.stamp_written)
            self.assertFalse(empty_cache.exists())
            self.assertEqual(len(sim_calls), 1)

            # Seed cache_dir normally.
            r_seed = lc.run_launch_check(cache_dir=cache_dir, **common)
            self.assertTrue(r_seed.stamp_written)
            self.assertEqual(len(sim_calls), 2)

            # --no-cache bypasses existing stamp and does not overwrite its timestamp.
            stamp_file = cache_dir / f"{r_seed.stamp_key}.json"
            orig_created = json.loads(stamp_file.read_text(encoding="utf-8"))["created_at"]
            clock[0] += 500.0
            r_nc_bypass = lc.run_launch_check(cache_dir=cache_dir, no_cache=True, **common)
            self.assertFalse(r_nc_bypass.cached)
            self.assertFalse(r_nc_bypass.stamp_written)
            self.assertEqual(len(sim_calls), 3)
            self.assertEqual(
                json.loads(stamp_file.read_text(encoding="utf-8"))["created_at"],
                orig_created,
            )

            # --force bypasses existing stamp AND refreshes timestamp on clean pass.
            clock[0] += 500.0
            r_force = lc.run_launch_check(cache_dir=cache_dir, force=True, **common)
            self.assertFalse(r_force.cached)
            self.assertTrue(r_force.stamp_written)
            self.assertEqual(len(sim_calls), 4)
            self.assertEqual(
                json.loads(stamp_file.read_text(encoding="utf-8"))["created_at"],
                clock[0],
            )

            # Subsequent normal run hits refreshed stamp with fresh age.
            clock[0] += 30.0
            r_hit = lc.run_launch_check(cache_dir=cache_dir, **common)
            self.assertTrue(r_hit.cached)
            self.assertEqual(r_hit.stamp_age_seconds, 30.0)
            self.assertEqual(len(sim_calls), 4)

    def test_expiry_at_24h_auto_prune_after_7d_and_corrupt_stamp_resilience(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            repo = root / "repo"
            _init_repo(repo)
            cache_dir = root / "stamps"
            clock = [1_765_350_000.0]
            sim_calls = []

            def fake_sim(**kwargs):
                sim_calls.append(kwargs)
                return kwargs["device"], kwargs["target_os"]

            common = dict(
                cwd=repo / "Clients/CantripIOS",
                project="Hermes.xcodeproj",
                scheme="Hermes",
                bundle_id="com.example.hermes",
                device="iPhone Duo",
                cache_dir=cache_dir,
                now=lambda: clock[0],
                run_cmd=_make_fake_run_cmd(),
                simulator_runner=fake_sim,
                say=lambda _: None,
            )

            r_seed = lc.run_launch_check(**common)
            self.assertTrue(r_seed.stamp_written)
            self.assertEqual(len(sim_calls), 1)

            # Place 3-day-old stamp (must survive prune) and 8-day-old stamp + stale .tmp (must be pruned).
            keep_3d = cache_dir / "keep3d.json"
            keep_3d.write_text(
                json.dumps({"created_at": clock[0] - 3 * 86400}),
                encoding="utf-8",
            )
            old_8d = cache_dir / "old8d.json"
            old_8d.write_text(
                json.dumps({"created_at": clock[0] - 8 * 86400}),
                encoding="utf-8",
            )
            old_tmp = cache_dir / ".abandoned.tmp"
            old_tmp.write_text("partial", encoding="utf-8")
            old_mtime = clock[0] - 8 * 86400
            os.utime(old_tmp, (old_mtime, old_mtime))

            # At 23h 59m -> still valid HIT, and >7d files are auto-pruned.
            clock[0] += (24 * 3600) - 60
            r_before_exp = lc.run_launch_check(**common)
            self.assertTrue(r_before_exp.cached)
            self.assertEqual(len(sim_calls), 1)
            self.assertTrue(keep_3d.exists(), "3-day-old stamp should not be pruned before 7d")
            self.assertFalse(old_8d.exists(), ">7-day-old stamp must be auto-pruned")
            self.assertFalse(old_tmp.exists(), ">7-day-old temp file must be auto-pruned")

            # At 24h 1s -> expired -> MISS -> re-runs and refreshes stamp.
            clock[0] += 61
            r_expired = lc.run_launch_check(**common)
            self.assertFalse(r_expired.cached)
            self.assertTrue(r_expired.stamp_written)
            self.assertEqual(len(sim_calls), 2)

            # Corrupt stamp JSON -> safely treated as MISS.
            stamp_file = cache_dir / f"{r_seed.stamp_key}.json"
            stamp_file.write_text("{corrupt json", encoding="utf-8")
            r_corrupt = lc.run_launch_check(**common)
            self.assertFalse(r_corrupt.cached)
            self.assertTrue(r_corrupt.stamp_written)
            self.assertEqual(len(sim_calls), 3)

            # Tampered stamp (mismatched field inside file) -> safely treated as MISS.
            tampered = json.loads(stamp_file.read_text(encoding="utf-8"))
            tampered["scheme"] = "TamperedScheme"
            stamp_file.write_text(json.dumps(tampered), encoding="utf-8")
            r_tampered = lc.run_launch_check(**common)
            self.assertFalse(r_tampered.cached)
            self.assertEqual(len(sim_calls), 4)

            # Symlinked stamp file -> ignored (must never follow symlinks).
            target_copy = root / "external-stamp.json"
            target_copy.write_text(stamp_file.read_text(encoding="utf-8"), encoding="utf-8")
            stamp_file.unlink()
            stamp_file.symlink_to(target_copy)
            r_sym = lc.run_launch_check(**common)
            self.assertFalse(r_sym.cached)
            self.assertTrue(r_sym.stamp_written)
            self.assertFalse(stamp_file.is_symlink(), "Stamp write must replace symlink with a regular file")
            self.assertEqual(len(sim_calls), 5)


class CLISubprocessIntegrationTests(unittest.TestCase):
    def test_cli_end_to_end_cache_hit_no_cache_and_unconditional_audit_archive(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            repo = root / "repo"
            head_sha = _init_repo(repo)
            cache_dir = root / "stamps"
            bin_dir = root / "fake-bin"
            bin_dir.mkdir()
            log_file = root / "invocations.log"

            # Fake Cantrip binary for simulator lease/release.
            fake_cantrip = bin_dir / "fake-cantrip"
            _write_executable(
                fake_cantrip,
                f"""#!/bin/sh
echo "cantrip:$*" >> "{log_file}"
if [ "$1" = "sim" ] && [ "$2" = "acquire" ]; then
  echo "FAKE-UDID-1234"
  echo "Use sim release LEASE-1" >&2
fi
exit 0
""",
            )

            # Fake xcodebuild: responds to -version and creates a fake .app on build.
            fake_xcodebuild = bin_dir / "xcodebuild"
            _write_executable(
                fake_xcodebuild,
                f"""#!/usr/bin/env python3
import plistlib, sys
from pathlib import Path
with open("{log_file}", "a", encoding="utf-8") as f:
    f.write("xcodebuild:" + " ".join(sys.argv[1:]) + "\\n")
if sys.argv[1:] == ["-version"]:
    print("Xcode 27.1\\nBuild version 27A9275")
    sys.exit(0)
if "-derivedDataPath" in sys.argv:
    dd = Path(sys.argv[sys.argv.index("-derivedDataPath") + 1])
    cfg = sys.argv[sys.argv.index("-configuration") + 1]
    app = dd / "Build/Products" / f"{{cfg}}-iphonesimulator/Hermes.app"
    app.mkdir(parents=True, exist_ok=True)
    (app / "Info.plist").write_bytes(plistlib.dumps({{"CFBundleIdentifier": "com.example.hermes"}}))
    sys.exit(0)
sys.exit(1)
""",
            )

            # Fake nm: outputs a SwiftUI symbol marker so audit_archive_stack_frames inspects it.
            fake_nm = bin_dir / "nm"
            _write_executable(
                fake_nm,
                f"""#!/bin/sh
echo "nm:$*" >> "{log_file}"
printf '%s\\n' '0000000100001000 T _$s6Hermes8ChatViewV4bodyQrvg'
printf '%s\\n' '0000000100001100 T _$s6Hermes9NextThingV'
exit 0
""",
            )

            # Fake xcrun: supports sdk version, objdump (clean or failing via env), swift-demangle, simctl.
            fake_xcrun = bin_dir / "xcrun"
            _write_executable(
                fake_xcrun,
                f"""#!/usr/bin/env python3
import os, sys
with open("{log_file}", "a", encoding="utf-8") as f:
    f.write("xcrun:" + " ".join(sys.argv[1:]) + "\\n")
args = sys.argv[1:]
if args == ["--sdk", "iphonesimulator", "--show-sdk-version"]:
    print("27.1")
    sys.exit(0)
if args and args[0] == "objdump":
    if os.environ.get("FAKE_ARCHIVE_FAIL") == "1":
        print("sub sp, sp, #0x5000\\nbl ___chkstk_darwin")
    else:
        print("sub sp, sp, #0x200\\nldr x9, [x8, #0x40]")
    sys.exit(0)
if args and args[0] == "swift-demangle":
    print("Hermes.ChatView.body.getter")
    sys.exit(0)
if len(args) >= 2 and args[0] == "simctl":
    if args[1] == "launch":
        # Return our own parent's live PID (the python test runner stays alive).
        print(f"com.example.hermes: {{os.getppid()}}")
    sys.exit(0)
sys.exit(0)
""",
            )

            good_archive = root / "Hermes.xcarchive"
            _create_fake_xcarchive(good_archive)

            env = os.environ.copy()
            env["PATH"] = f"{bin_dir}:{env.get('PATH', '')}"
            env["CANTRIP_BIN"] = str(fake_cantrip)
            env["CANTRIP_LAUNCH_CHECK_CACHE_DIR"] = str(cache_dir)

            base_cmd = [
                sys.executable,
                str(LAUNCH_CHECK_SCRIPT),
                "--project", "Hermes.xcodeproj",
                "--scheme", "Hermes",
                "--bundle-id", "com.example.hermes",
                "--configuration", "Release",
                "--device", "iPhone Duo",
                "--stay-alive", "0.05",
            ]

            # 1. Local pre-push run (no --audit-archive) -> builds, launches, records stamp.
            p1 = subprocess.run(
                base_cmd,
                cwd=repo / "Clients/CantripIOS",
                env=env,
                capture_output=True,
                text=True,
            )
            self.assertEqual(p1.returncode, 0, p1.stdout + p1.stderr)
            self.assertIn("recorded pass stamp", p1.stdout)
            log1 = log_file.read_text(encoding="utf-8")
            self.assertIn("cantrip:sim acquire --device iPhone Duo", log1)
            self.assertIn("xcodebuild:-project Hermes.xcodeproj", log1)
            self.assertIn("xcrun:simctl launch", log1)

            # 2. CI run WITH --audit-archive -> hits stamp (no build/sim) AND executes audit-archive!
            log_file.write_text("", encoding="utf-8")
            p2 = subprocess.run(
                base_cmd + ["--audit-archive", str(good_archive)],
                cwd=repo / "Clients/CantripIOS",
                env=env,
                capture_output=True,
                text=True,
            )
            self.assertEqual(p2.returncode, 0, p2.stdout + p2.stderr)
            self.assertIn("PASS: Release arm64 stack audit (1 SwiftUI view functions clean)", p2.stdout)
            self.assertIn("PASS (cached):", p2.stdout)
            self.assertIn(head_sha[:8], p2.stdout)
            log2 = log_file.read_text(encoding="utf-8")
            self.assertIn("nm:-n", log2, "--audit-archive must inspect dSYM on cache hit")
            self.assertIn("xcrun:objdump", log2, "--audit-archive must disassemble binary on cache hit")
            self.assertNotIn("cantrip:sim acquire", log2, "Must not acquire simulator on cache hit")
            self.assertNotIn("xcodebuild:-project", log2, "Must not run xcodebuild build on cache hit")
            self.assertNotIn("xcrun:simctl", log2, "Must not touch simctl on cache hit")

            # 3. CI run with failing arm64 stack audit MUST fail even on valid simulator stamp!
            fail_env = dict(env, FAKE_ARCHIVE_FAIL="1")
            p3 = subprocess.run(
                base_cmd + ["--audit-archive", str(good_archive)],
                cwd=repo / "Clients/CantripIOS",
                env=fail_env,
                capture_output=True,
                text=True,
            )
            self.assertEqual(p3.returncode, 1)
            self.assertIn("::error::Release launch check failed:", p3.stderr)
            self.assertIn("chkstk=1", p3.stderr)

            # 4. --no-cache bypasses stamp and re-runs full simulator build+launch.
            log_file.write_text("", encoding="utf-8")
            p4 = subprocess.run(
                base_cmd + ["--no-cache"],
                cwd=repo / "Clients/CantripIOS",
                env=env,
                capture_output=True,
                text=True,
            )
            self.assertEqual(p4.returncode, 0, p4.stdout + p4.stderr)
            log4 = log_file.read_text(encoding="utf-8")
            self.assertIn("cantrip:sim acquire", log4)
            self.assertIn("xcodebuild:-project Hermes.xcodeproj", log4)
            self.assertIn("xcrun:simctl launch", log4)


class SimulatorLeaseAndBuildFolderTests(unittest.TestCase):
    def test_cantrip_bin_that_is_not_runnable_stops_instead_of_picking_a_simulator(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            missing = str(Path(tmp) / "no-such-cantrip")
            with self.assertRaises(lc.LaunchCheckError) as ctx:
                lc.find_cantrip_binary({"CANTRIP_BIN": missing})
            self.assertIn("no simulator can be leased", str(ctx.exception))

    def test_cantrip_bin_is_used_when_runnable(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            fake = Path(tmp) / "Cantrip"
            fake.write_text("#!/bin/sh\nexit 0\n")
            fake.chmod(0o755)
            self.assertEqual(lc.find_cantrip_binary({"CANTRIP_BIN": str(fake)}), fake)

    def test_worktree_finds_the_main_checkout(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            main = Path(tmp) / "main"
            main.mkdir()
            _git(main, "init", "-q", "-b", "main")
            (main / "a.txt").write_text("a\n")
            _git(main, "add", "a.txt")
            _git(main, "commit", "-q", "-m", "init")
            tree = Path(tmp) / "tree"
            _git(main, "worktree", "add", "-q", str(tree), "-b", "child")
            self.assertEqual(lc.primary_checkout(tree).resolve(), main.resolve())
            self.assertIsNone(lc.primary_checkout(Path(tmp) / "not-a-repo"))


if __name__ == "__main__":
    unittest.main()
