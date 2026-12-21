#!/usr/bin/env python3
"""Path-scoped iOS live SSE streaming UI gate with clean-commit SHA stamp caching.

Pipeline:
1. Optional path-scoping (`--diff-base <ref>`): skips non-iOS commits cleanly with exit 0.
2. Clean-commit SHA-256 pass-stamp check (`~/.cache/Cantrip/ui-smoothness-stamps/`, 24h TTL):
   keys on HEAD, `Clients/CantripIOS` tree SHA, gate/watch/fixture script SHAs, Xcode/SDK
   version, device/OS, test target, and numeric thresholds. Dirty trees always run live.
3. Leases a pool simulator via `cantrip sim acquire` (NEVER calls simctl create/delete/erase,
   NEVER touches physical devices) and releases it in `finally`.
4. Runs `xcodebuild build-for-testing` first so video capture records only live UI execution.
5. Launches loopback SSE fixture host (`Scripts/ui-smoothness-fixture-host.py`), wraps
   `xcodebuild test-without-building -collect-test-diagnostics never -resultBundlePath ...`
   inside `Scripts/sim-watch.py` (60fps MP4 + flicker/jump/freeze analysis + 4x3 contact sheet).
6. Enforces:
   - `xcrun xcresulttool get test-results summary --compact`: Passed, total >= min_tests,
     passed >= min_tests, failed == 0, skipped == 0 (rejects 0-test / build-only / skipped runs)
   - In-app `CADisplayLink` probe (`smoothness-probe.json`): it recorded frames, streaming/prepend
     anchor drift <= threshold, unexpected scroll reversals == 0
   - `sim-watch.py` `report.json`: flicker events <= threshold, unexpected jumps <= threshold,
     blank frames <= threshold
   - Zero new `.ips` crash reports for the app bundle ID
7. Logs, and never fails on: hitch ratios, the longest stall, frame counts and frozen runs. They
   follow how busy the Mac is (owner's decision, 2026-12-21; see `load_information`).
"""
from __future__ import annotations

import argparse
import fnmatch
import hashlib
import json
import math
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.request
from pathlib import Path
from typing import Any, Callable

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parent
DIAGNOSTIC_REPORTS = Path.home() / "Library" / "Logs" / "DiagnosticReports"
STAMP_SCHEMA_VERSION = 1
STAMP_TTL_SECONDS = 24 * 60 * 60
STAMP_PRUNE_AGE_SECONDS = 7 * 24 * 60 * 60
MAX_STAMP_FILE_BYTES = 16 * 1024
CACHE_DIR_ENV_VAR = "CANTRIP_UI_SMOOTHNESS_CACHE_DIR"

IOS_UI_SCOPE_GLOBS = (
    "Clients/CantripIOS/**",
    "Scripts/sim-watch.py",
    "Scripts/ui-smoothness-fixture-host.py",
    "Scripts/ios-ui-smoothness-gate.py",
)

DEFAULT_TEST_TARGET = "HermesUITests/CantripStreamingSmoothnessUITests"
DEFAULT_MAX_ANCHOR_DRIFT_PT = 2.0
DEFAULT_MAX_FLICKER_EVENTS = 0
DEFAULT_MAX_SCROLL_JUMPS = 0
DEFAULT_MAX_BLANK_FRAMES = 0
# sim-watch marks its contact sheet FAIL past this many frozen runs; here they're information.
FROZEN_RUNS_NOT_LIMITED = 1_000_000
# How long the UI test may take, to stop one that hangs. It isn't a speed limit: the test takes about
# 80 s on a quiet Mac, but five runs on 2026-12-19 whose test passed were failed by the old 180 s.
UI_TEST_HANG_SECONDS = 420


class UISmoothnessGateError(RuntimeError):
    pass


def _say(msg: str) -> None:
    print(msg, flush=True)


def _format_age(seconds: float) -> str:
    total = max(0, int(seconds))
    if total < 60:
        return f"{total}s"
    minutes, secs = divmod(total, 60)
    if minutes < 60:
        return f"{minutes}m {secs}s" if secs else f"{minutes}m"
    hours, minutes = divmod(minutes, 60)
    return f"{hours}h {minutes}m" if minutes else f"{hours}h"


def _expand_path(raw: str, env: dict[str, str]) -> Path:
    if raw == "~" or raw.startswith("~/"):
        home = env.get("HOME", "").strip()
        if home:
            return Path(home) / raw[2:] if raw.startswith("~/") else Path(home)
    return Path(raw).expanduser()


def resolve_cache_dir(cache_dir_arg: str = "", env: dict[str, str] | None = None) -> Path:
    src_env = env if env is not None else os.environ
    if cache_dir_arg and cache_dir_arg.strip():
        return _expand_path(cache_dir_arg.strip(), src_env)
    env_dir = src_env.get(CACHE_DIR_ENV_VAR, "").strip()
    if env_dir:
        return _expand_path(env_dir, src_env)
    home = src_env.get("HOME", "").strip()
    base = Path(home) if home else Path.home()
    return base / ".cache" / "Cantrip" / "ui-smoothness-stamps"


def path_matches_scope(rel_path: str, globs: tuple[str, ...] = IOS_UI_SCOPE_GLOBS) -> bool:
    norm = rel_path.strip().lstrip("./").replace("\\", "/")
    if not norm:
        return False
    for pattern in globs:
        if pattern.endswith("/**"):
            prefix = pattern[:-3].rstrip("/") + "/"
            if norm.startswith(prefix) or norm == prefix[:-1]:
                return True
        elif fnmatch.fnmatch(norm, pattern):
            return True
    return False


def changed_files_since(
    repo_root: Path,
    diff_base: str,
    env: dict[str, str] | None = None,
    run_cmd: Callable[..., subprocess.CompletedProcess] = subprocess.run,
) -> list[str]:
    files: set[str] = set()
    diff_proc = run_cmd(
        ["git", "diff", "--name-only", f"{diff_base}...HEAD"],
        cwd=repo_root,
        env=env,
        capture_output=True,
        text=True,
        timeout=30,
    )
    if diff_proc.returncode != 0:
        # Fallback to two-dot diff when merge-base is unavailable (shallow clone).
        diff_proc = run_cmd(
            ["git", "diff", "--name-only", diff_base, "HEAD"],
            cwd=repo_root,
            env=env,
            capture_output=True,
            text=True,
            timeout=30,
        )
    if diff_proc.returncode == 0:
        for line in (diff_proc.stdout or "").splitlines():
            if line.strip():
                files.add(line.strip())

    status_proc = run_cmd(
        ["git", "status", "--porcelain", "--untracked-files=normal"],
        cwd=repo_root,
        env=env,
        capture_output=True,
        text=True,
        timeout=30,
    )
    if status_proc.returncode == 0:
        for line in (status_proc.stdout or "").splitlines():
            if len(line) >= 4:
                entry = line[3:].strip()
                if " -> " in entry:
                    entry = entry.split(" -> ", 1)[1].strip()
                if entry:
                    files.add(entry)
    return sorted(files)


def should_run_for_diff(changed_paths: list[str], globs: tuple[str, ...] = IOS_UI_SCOPE_GLOBS) -> tuple[bool, list[str]]:
    matched = [p for p in changed_paths if path_matches_scope(p, globs)]
    return (len(matched) > 0, matched)


def resolve_git_state(
    repo_root: Path,
    env: dict[str, str] | None = None,
    run_cmd: Callable[..., subprocess.CompletedProcess] = subprocess.run,
) -> dict[str, Any]:
    try:
        head = run_cmd(
            ["git", "rev-parse", "HEAD"],
            cwd=repo_root,
            env=env,
            capture_output=True,
            text=True,
            timeout=15,
        )
        head_sha = (head.stdout or "").strip()
        if head.returncode != 0 or not head_sha:
            return {"in_repo": False, "is_clean": False, "head_sha": "", "ios_tree_sha": "", "reason": "unable to resolve HEAD"}

        tree = run_cmd(
            ["git", "rev-parse", "HEAD:Clients/CantripIOS"],
            cwd=repo_root,
            env=env,
            capture_output=True,
            text=True,
            timeout=15,
        )
        ios_tree_sha = (tree.stdout or "").strip() if tree.returncode == 0 else ""

        status = run_cmd(
            ["git", "status", "--porcelain", "--untracked-files=normal"],
            cwd=repo_root,
            env=env,
            capture_output=True,
            text=True,
            timeout=30,
        )
        if status.returncode != 0:
            return {"in_repo": False, "is_clean": False, "head_sha": head_sha, "ios_tree_sha": ios_tree_sha, "reason": "git status failed"}
        is_clean = (status.stdout or "").strip() == ""
        return {
            "in_repo": True,
            "is_clean": is_clean,
            "head_sha": head_sha,
            "ios_tree_sha": ios_tree_sha,
            "reason": "" if is_clean else "dirty git working tree",
        }
    except (OSError, subprocess.TimeoutExpired) as exc:
        return {"in_repo": False, "is_clean": False, "head_sha": "", "ios_tree_sha": "", "reason": f"git error: {exc}"}


def resolve_xcode_toolchain(
    env: dict[str, str],
    run_cmd: Callable[..., subprocess.CompletedProcess] = subprocess.run,
) -> tuple[str, str] | None:
    try:
        ver = run_cmd(["xcodebuild", "-version"], env=env, capture_output=True, text=True, timeout=30)
        if ver.returncode != 0:
            return None
        xcode_ver = "\n".join(line.strip() for line in (ver.stdout or "").splitlines() if line.strip())
        if not xcode_ver:
            return None
        sdk = run_cmd(["xcrun", "--sdk", "iphonesimulator", "--show-sdk-version"], env=env, capture_output=True, text=True, timeout=30)
        sim_sdk = (sdk.stdout or "").strip() if sdk.returncode == 0 else ""
        return xcode_ver, sim_sdk
    except (OSError, subprocess.TimeoutExpired):
        return None


def file_sha256(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def build_stamp_payload(
    *,
    git_head: str,
    ios_tree_sha: str,
    gate_script_sha: str,
    watch_script_sha: str,
    fixture_script_sha: str,
    xcode_version: str,
    simulator_sdk: str,
    device: str,
    target_os: str,
    test_target: str,
    thresholds: dict[str, Any],
) -> dict[str, Any]:
    return {
        "schema_version": STAMP_SCHEMA_VERSION,
        "git_head": git_head,
        "ios_tree_sha": ios_tree_sha,
        "gate_script_sha": gate_script_sha,
        "watch_script_sha": watch_script_sha,
        "fixture_script_sha": fixture_script_sha,
        "xcode_version": xcode_version,
        "simulator_sdk": simulator_sdk,
        "device": device,
        "target_os": target_os,
        "test_target": test_target,
        "thresholds": thresholds,
    }


def compute_stamp_key(payload: dict[str, Any]) -> str:
    canonical = json.dumps(payload, sort_keys=True, separators=(",", ":"), allow_nan=False).encode("utf-8")
    return hashlib.sha256(canonical).hexdigest()


def prune_stale_stamps(cache_dir: Path, now_ts: float, max_age_s: float = STAMP_PRUNE_AGE_SECONDS) -> None:
    if not cache_dir.is_dir():
        return
    for item in cache_dir.glob("*.json"):
        try:
            if item.is_symlink() or not item.is_file():
                continue
            if now_ts - item.stat().st_mtime > max_age_s:
                item.unlink(missing_ok=True)
        except OSError:
            continue


def read_valid_stamp(
    cache_dir: Path,
    key: str,
    expected_payload: dict[str, Any],
    now_ts: float,
    ttl_seconds: float = STAMP_TTL_SECONDS,
) -> tuple[dict[str, Any] | None, float | None]:
    path = cache_dir / f"{key}.json"
    if not path.is_file() or path.is_symlink():
        return None, None
    try:
        if path.stat().st_size > MAX_STAMP_FILE_BYTES:
            return None, None
        data = json.loads(path.read_text(encoding="utf-8"))
    except Exception:
        return None, None
    if not isinstance(data, dict) or data.get("key") != key:
        return None, None
    for field, expected in expected_payload.items():
        if data.get(field) != expected:
            return None, None
    created_at = data.get("created_at")
    if isinstance(created_at, bool) or not isinstance(created_at, (int, float)) or not math.isfinite(created_at):
        return None, None
    age = now_ts - float(created_at)
    if age < -60.0:
        return None, None
    clamped = max(0.0, age)
    if clamped > ttl_seconds:
        return None, clamped
    return data, clamped


def write_pass_stamp(
    cache_dir: Path,
    key: str,
    payload: dict[str, Any],
    now_ts: float,
    extra: dict[str, Any] | None = None,
) -> Path:
    cache_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
    record = dict(payload)
    if extra:
        record["summary"] = extra
    record["key"] = key
    record["created_at"] = float(now_ts)
    dest = cache_dir / f"{key}.json"
    tmp_path: Path | None = None
    try:
        with tempfile.NamedTemporaryFile(
            mode="w",
            encoding="utf-8",
            dir=cache_dir,
            prefix=f".{key[:12]}-",
            suffix=".tmp",
            delete=False,
        ) as tmp:
            tmp_path = Path(tmp.name)
            json.dump(record, tmp, indent=2, sort_keys=True, allow_nan=False)
            tmp.write("\n")
            tmp.flush()
        os.replace(tmp_path, dest)
        return dest
    except Exception:
        if tmp_path is not None:
            tmp_path.unlink(missing_ok=True)
        raise


def validate_xcresult_summary(summary: dict[str, Any], min_tests: int = 1) -> dict[str, int]:
    """Enforces actual non-zero executed UI test pass counts (rejects build-only or skipped runs)."""
    result = str(summary.get("result") or "")
    total = int(summary.get("totalTestCount") or 0)
    passed = int(summary.get("passedTests") or 0)
    failed = int(summary.get("failedTests") or 0)
    skipped = int(summary.get("skippedTests") or 0)

    if result.lower() != "passed":
        failures = summary.get("testFailures") or []
        detail = "; ".join(
            f"{f.get('testName', '?')}: {f.get('failureText', '')}" for f in failures[:5] if isinstance(f, dict)
        )
        raise UISmoothnessGateError(
            f"xcresulttool reported result={result!r} (passed={passed}, failed={failed}, skipped={skipped})"
            + (f" — {detail}" if detail else "")
        )
    if total < min_tests or passed < min_tests:
        raise UISmoothnessGateError(
            f"Rejected build-only/0-test run: xcresulttool reported totalTestCount={total}, passedTests={passed} (required >= {min_tests})"
        )
    if failed != 0:
        raise UISmoothnessGateError(f"xcresulttool reported {failed} failed test(s)")
    if skipped != 0:
        raise UISmoothnessGateError(
            f"Rejected skipped UI test run: xcresulttool reported skippedTests={skipped} (must execute all tests)"
        )
    return {"total": total, "passed": passed, "failed": failed, "skipped": skipped}


def read_xcresult_summary(
    xcresult_path: Path,
    env: dict[str, str],
    run_cmd: Callable[..., subprocess.CompletedProcess] = subprocess.run,
) -> dict[str, Any]:
    if not xcresult_path.exists():
        raise UISmoothnessGateError(f"Result bundle not found: {xcresult_path}")
    proc = run_cmd(
        ["xcrun", "xcresulttool", "get", "test-results", "summary", "--path", str(xcresult_path), "--compact"],
        env=env,
        capture_output=True,
        text=True,
        timeout=60,
    )
    if proc.returncode != 0:
        raise UISmoothnessGateError(
            f"xcresulttool summary failed ({proc.returncode}): {(proc.stderr or proc.stdout).strip()}"
        )
    try:
        data = json.loads(proc.stdout)
    except json.JSONDecodeError as exc:
        raise UISmoothnessGateError(f"xcresulttool returned invalid JSON: {exc}") from exc
    if not isinstance(data, dict):
        raise UISmoothnessGateError("xcresulttool summary was not a JSON object")
    return data


def validate_probe_metrics(
    metrics: dict[str, Any],
    *,
    max_anchor_drift_pt: float = DEFAULT_MAX_ANCHOR_DRIFT_PT,
) -> list[str]:
    """What the in-app probe saw that fails the gate. Hitch time isn't here: see `load_information`."""
    violations: list[str] = []
    stream_drift = float(metrics.get("maxStreamingAnchorDriftPt") or 0.0)
    prepend_drift = float(metrics.get("maxPrependAnchorDriftPt") or 0.0)
    reversals = int(metrics.get("unexpectedScrollReversals") or 0)

    # Not a frame rate: a probe that never ran would make the checks below pass on nothing.
    if int(metrics.get("totalFrames") or 0) <= 0:
        violations.append("the in-app probe recorded no frames, so drift and reversals were not measured")
    if stream_drift > max_anchor_drift_pt:
        violations.append(f"maxStreamingAnchorDriftPt={stream_drift:.2f} pt > {max_anchor_drift_pt:.2f} pt")
    if prepend_drift > max_anchor_drift_pt:
        violations.append(f"maxPrependAnchorDriftPt={prepend_drift:.2f} pt > {max_anchor_drift_pt:.2f} pt")
    if reversals > 0:
        violations.append(f"unexpectedScrollReversals={reversals} > 0")
    return violations


def validate_watch_report(
    report: dict[str, Any],
    *,
    max_flicker_events: int = DEFAULT_MAX_FLICKER_EVENTS,
    max_scroll_jumps: int = DEFAULT_MAX_SCROLL_JUMPS,
    max_blank_frames: int = DEFAULT_MAX_BLANK_FRAMES,
) -> list[str]:
    """What the recording shows that fails the gate. Frozen runs aren't here: see `load_information`."""
    violations: list[str] = []
    if int(report.get("frame_count") or 0) <= 0:
        violations.append("sim watch recorded no frames, so the recording was not checked")
    flickers = int(report.get("flicker_count") or 0)
    jumps = int(report.get("scroll_jump_count") or 0)
    reversals = int(report.get("scroll_reversal_count") or 0)
    sustained_blanks = int(report.get("sustained_blank_count") or 0)
    blank_ratio = float(report.get("blank_frame_ratio") or 0.0)

    if flickers > max_flicker_events:
        violations.append(f"sim watch detected {flickers} A->B->A flicker event(s) (max {max_flicker_events})")
    if jumps > max_scroll_jumps:
        violations.append(f"sim watch detected {jumps} unexpected scroll jump(s) (max {max_scroll_jumps})")
    if reversals > max_scroll_jumps:
        violations.append(f"sim watch detected {reversals} unexpected scroll reversal(s) (max {max_scroll_jumps})")
    if sustained_blanks > max_blank_frames:
        violations.append(f"sim watch detected {sustained_blanks} sustained blank span(s) (max {max_blank_frames})")
    if blank_ratio > 0.35:
        violations.append(f"sim watch blank_frame_ratio={blank_ratio:.3f} > 0.350")
    return violations


def load_information(metrics: dict[str, Any], report: dict[str, Any]) -> str:
    """Timing numbers for the log only. They follow how busy the Mac is, not only the app: one commit
    measured 11.05 ms/s of streaming hitches on a loaded Mac and 6.18 on a quiet one. The owner
    removed them as limits on 2026-12-21; don't make them pass/fail again."""
    def number(source: dict[str, Any], key: str) -> float:
        return float(source.get(key) or 0.0)

    return (
        "INFO, not pass/fail (depends on machine load): "
        f"streamingHitch={number(metrics, 'streamingHitchTimeRatioMsPerSec'):.2f}ms/s | "
        f"fullRunHitch={number(metrics, 'hitchTimeRatioMsPerSec'):.2f}ms/s | "
        f"maxStall={number(metrics, 'maxMainThreadStallMs'):.1f}ms | "
        f"probeFrames={int(number(metrics, 'totalFrames'))} | "
        f"recordedFrames={int(number(report, 'frame_count'))} | "
        f"frozenRuns={int(number(report, 'active_frozen_run_count'))} "
        f"(longest {number(report, 'max_active_frozen_ms'):.0f}ms)"
    )


def collect_violations(
    metrics: dict[str, Any], report: dict[str, Any], crashes: list[Path], thresholds: dict[str, Any]
) -> list[str]:
    """Everything that fails the gate once the UI test itself has passed."""
    return (
        validate_probe_metrics(metrics, max_anchor_drift_pt=thresholds["max_anchor_drift_pt"])
        + validate_watch_report(
            report,
            max_flicker_events=thresholds["max_flicker_events"],
            max_scroll_jumps=thresholds["max_scroll_jumps"],
            max_blank_frames=thresholds["max_blank_frames"],
        )
        + [f"New crash report detected: {p}" for p in crashes]
    )


def _primary_checkout(repo: Path, env: dict[str, str]) -> Path | None:
    """The main checkout a git worktree belongs to (where the built Cantrip.app lives)."""
    try:
        proc = subprocess.run(
            ["git", "-C", str(repo), "rev-parse", "--path-format=absolute", "--git-common-dir"],
            capture_output=True, text=True, env=env, timeout=10,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    common = (proc.stdout or "").strip()
    if proc.returncode != 0 or not common.startswith("/"):
        return None
    return Path(common).parent


def _find_cantrip_binary(env: dict[str, str]) -> Path | None:
    """The Cantrip binary that leases simulators. `CANTRIP_BIN` (set by Cantrip's gate runner)
    is a promise of a lease: when it names nothing runnable the gate stops instead of picking a
    simulator some other run may be recording on."""
    env_bin = env.get("CANTRIP_BIN", "").strip()
    if env_bin:
        path = Path(env_bin)
        if path.is_file() and os.access(path, os.X_OK):
            return path
        raise UISmoothnessGateError(f"CANTRIP_BIN={env_bin} is not runnable, so no simulator can be leased")
    primary = _primary_checkout(REPO_ROOT, env)
    candidates = [
        REPO_ROOT / "Cantrip.app/Contents/MacOS/Cantrip",
        primary / "Cantrip.app/Contents/MacOS/Cantrip" if primary and primary != REPO_ROOT else None,
        Path("/Applications/Cantrip.app/Contents/MacOS/Cantrip"),
    ]
    for path in candidates:
        if path and path.is_file() and os.access(path, os.X_OK):
            return path
    return None


ARTIFACT_BUILDS_KEPT = 2


def prune_artifact_builds(artifacts_root: Path, keep: int = ARTIFACT_BUILDS_KEPT) -> list[Path]:
    """Removes the build folder (`DerivedData`, a gigabyte or two each) from all but the newest
    `keep` runs under `artifacts_root`. Their logs, probes and screenshots stay."""
    removed: list[Path] = []
    try:
        runs = sorted((d for d in artifacts_root.iterdir() if d.is_dir() and not d.is_symlink()),
                      key=lambda d: d.name, reverse=True)
    except OSError:
        return removed
    for run in runs[max(keep, 0):]:
        build = run / "DerivedData"
        if build.is_dir() and not build.is_symlink():
            shutil.rmtree(build, ignore_errors=True)
            removed.append(build)
    return removed


def default_derived_data(out_dir: Path, env: dict[str, str]) -> Path:
    """Where the gate builds: Cantrip's gate runner gives each repository one cache folder that
    outlives the run (`CANTRIP_GATE_CACHE_DIR`), so the build is incremental; else the run's own."""
    gate_cache = env.get("CANTRIP_GATE_CACHE_DIR", "").strip()
    if gate_cache and Path(gate_cache).is_absolute():
        return Path(gate_cache) / "ui-smoothness-DerivedData"
    return out_dir / "DerivedData"


def _pick_available_simulator(env: dict[str, str], prefer_duo: bool, target_os: str) -> tuple[str, str, bool]:
    proc = subprocess.run(
        ["xcrun", "simctl", "list", "devices", "available", "-j"],
        capture_output=True,
        text=True,
        env=env,
        timeout=30,
    )
    if proc.returncode != 0:
        raise UISmoothnessGateError(f"simctl list failed: {proc.stderr.strip()}")
    data = json.loads(proc.stdout)
    want_os = [int(x) for x in re.findall(r"\d+", target_os)]
    candidates: list[tuple[list[int], int, str, str, bool]] = []
    for runtime_id, devs in (data.get("devices") or {}).items():
        if "iOS" not in runtime_id:
            continue
        ver = [int(x) for x in re.findall(r"\d+", runtime_id)]
        if want_os and ver[: len(want_os)] != want_os:
            continue
        for dev in devs:
            if not dev.get("isAvailable", True):
                continue
            name = dev.get("name", "")
            if "iPhone" not in name:
                continue
            is_duo = "Duo" in name
            if prefer_duo != is_duo:
                continue
            booted = dev.get("state") == "Booted"
            candidates.append((ver, 0 if not booted else -1, name, dev["udid"], booted))
    if not candidates and prefer_duo:
        return _pick_available_simulator(env, prefer_duo=False, target_os=target_os)
    if not candidates and target_os:
        return _pick_available_simulator(env, prefer_duo=prefer_duo, target_os="")
    if not candidates:
        raise UISmoothnessGateError("No available iPhone simulator found")
    candidates.sort(key=lambda c: (c[0], c[1], c[2]), reverse=True)
    _, _, name, udid, booted = candidates[0]
    return udid, name, booted


class SimulatorLease:
    def __init__(self, env: dict[str, str], device: str = "iPhone Duo", os_version: str = "") -> None:
        self.env = env
        self.device = device
        self.os_version = os_version.strip()
        self.resolved_device = device
        self.cantrip = _find_cantrip_binary(env)
        self.udid: str | None = None
        self.lease_id: str | None = None
        self.was_booted = False

    def __enter__(self) -> str:
        if self.cantrip:
            cmd = [str(self.cantrip), "sim", "acquire", "--device", self.device]
            if self.os_version:
                cmd += ["--os", self.os_version]
            proc = subprocess.run(cmd, capture_output=True, text=True, env=self.env, timeout=180)
            if proc.returncode != 0 and self.device != "iPhone":
                _say(f"[ui-smoothness] {self.device} unavailable, falling back to iPhone")
                self.resolved_device = "iPhone"
                proc = subprocess.run(
                    [str(self.cantrip), "sim", "acquire", "--device", "iPhone"],
                    capture_output=True,
                    text=True,
                    env=self.env,
                    timeout=180,
                )
            if proc.returncode != 0:
                raise UISmoothnessGateError(
                    f"cantrip sim acquire failed ({proc.returncode}): {(proc.stderr or proc.stdout).strip()}"
                )
            lines = [ln.strip() for ln in (proc.stdout or "").splitlines() if ln.strip()]
            if not lines:
                raise UISmoothnessGateError("cantrip sim acquire returned no UDID")
            self.udid = lines[-1]
            m = re.search(r"sim release\s+([A-Za-z0-9_-]+)", (proc.stderr or "") + "\n" + (proc.stdout or ""))
            self.lease_id = m.group(1) if m else None
            _say(f"[ui-smoothness] leased simulator {self.udid} ({self.resolved_device})")
        else:
            self.udid, name, self.was_booted = _pick_available_simulator(
                self.env, prefer_duo=("Duo" in self.device), target_os=self.os_version
            )
            if "Duo" in self.device and "Duo" not in name:
                self.resolved_device = "iPhone"
            _say(f"[ui-smoothness] using simulator {name} ({self.udid})")

        subprocess.run(["xcrun", "simctl", "boot", self.udid], capture_output=True, text=True, env=self.env, timeout=60)
        boot = subprocess.run(
            ["xcrun", "simctl", "bootstatus", self.udid, "-b"],
            capture_output=True,
            text=True,
            env=self.env,
            timeout=120,
        )
        if boot.returncode != 0:
            raise UISmoothnessGateError(f"Simulator {self.udid} failed to boot: {(boot.stderr or boot.stdout).strip()}")
        return self.udid

    def __exit__(self, exc_type, exc, tb) -> None:
        if self.cantrip:
            cmd = [str(self.cantrip), "sim", "release"] + ([self.lease_id] if self.lease_id else [])
            subprocess.run(cmd, capture_output=True, text=True, env=self.env, timeout=60)
        elif self.udid and not self.was_booted:
            subprocess.run(["xcrun", "simctl", "shutdown", self.udid], capture_output=True, text=True, env=self.env, timeout=60)


CRASHED_SIMULATOR_RX = re.compile(r'"procPath"\s*:\s*"[^"]*CoreSimulator\\?/Devices\\?/([0-9A-Fa-f-]{36})')


def find_new_crash_reports(bundle_id: str, since_ts: float, udid: str) -> list[Path]:
    """New crash reports of the app on simulator `udid`. Other tabs run the same app on theirs, and
    all their reports land in one folder; one that names no simulator counts."""
    if not DIAGNOSTIC_REPORTS.is_dir():
        return []
    hits: list[tuple[float, Path]] = []
    for path in DIAGNOSTIC_REPORTS.glob("*.ips"):
        try:
            st = path.stat()
            if st.st_mtime < since_ts - 2.0:
                continue
            with path.open("r", errors="replace") as f:
                hdr = json.loads(f.readline())
                body = f.read()
            if hdr.get("bundleID") == bundle_id:
                crashed_on = CRASHED_SIMULATOR_RX.search(body)
                if crashed_on and crashed_on.group(1).lower() != udid.lower():
                    continue
                hits.append((st.st_mtime, path))
        except Exception:
            continue
    hits.sort(reverse=True)
    return [p for _, p in hits]


def _start_fixture_host(out_dir: Path, env: dict[str, str]) -> tuple[subprocess.Popen[str], dict[str, Any]]:
    ready_file = out_dir / "fixture-host.json"
    ready_file.unlink(missing_ok=True)
    proc = subprocess.Popen(
        [
            sys.executable,
            str(SCRIPT_DIR / "ui-smoothness-fixture-host.py"),
            "--port",
            "0",
            "--ready-file",
            str(ready_file),
        ],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        env=env,
    )
    deadline = time.time() + 10.0
    while time.time() < deadline:
        if proc.poll() is not None:
            stderr = (proc.stderr.read() if proc.stderr else "").strip()
            raise UISmoothnessGateError(f"Fixture host exited early ({proc.returncode}): {stderr}")
        if ready_file.is_file():
            info = json.loads(ready_file.read_text(encoding="utf-8"))
            try:
                with urllib.request.urlopen(f"{info['url']}/health", timeout=2) as resp:
                    if resp.status == 200:
                        return proc, info
            except Exception:
                pass
        time.sleep(0.1)
    proc.terminate()
    raise UISmoothnessGateError("Timed out waiting for loopback SSE fixture host to become ready")


def _read_probe_json(probe_path: Path, udid: str, bundle_id: str, env: dict[str, str]) -> dict[str, Any]:
    if probe_path.is_file():
        return json.loads(probe_path.read_text(encoding="utf-8"))
    # Fallback: read from simulator app Documents container
    proc = subprocess.run(
        ["xcrun", "simctl", "get_app_container", udid, bundle_id, "data"],
        capture_output=True,
        text=True,
        env=env,
        timeout=30,
    )
    if proc.returncode == 0 and proc.stdout.strip():
        doc_path = Path(proc.stdout.strip()) / "Documents" / "smoothness-probe.json"
        if doc_path.is_file():
            shutil.copy2(doc_path, probe_path)
            return json.loads(doc_path.read_text(encoding="utf-8"))
    raise UISmoothnessGateError(f"Smoothness probe JSON not found at {probe_path} or app Documents container")


def _resolve_watch_python(env: dict[str, str]) -> str:
    """Prefers a Python interpreter that has numpy + PIL (system /usr/bin/python3 on macOS)."""
    candidates: list[str] = []
    for p in ("/usr/bin/python3", sys.executable, shutil.which("python3") or ""):
        if p and p not in candidates and Path(p).is_file():
            candidates.append(p)
    for py in candidates:
        probe = subprocess.run(
            [py, "-c", "import numpy, PIL"],
            capture_output=True,
            text=True,
            env=env,
            timeout=10,
        )
        if probe.returncode == 0:
            return py
    return "/usr/bin/python3" if Path("/usr/bin/python3").is_file() else sys.executable


def _resolve_bundle_id(project_yml: Path) -> str:
    if project_yml.is_file():
        m = re.search(r"PRODUCT_BUNDLE_IDENTIFIER:\s*([A-Za-z0-9_.-]+)", project_yml.read_text(encoding="utf-8"))
        if m:
            return m.group(1)
    raise UISmoothnessGateError(f"Could not resolve PRODUCT_BUNDLE_IDENTIFIER from {project_yml}; pass --bundle-id")


def run_gate(args: argparse.Namespace) -> int:
    env = os.environ.copy()
    env.setdefault("PYTHONDONTWRITEBYTECODE", "1")
    repo_root = Path(args.repo_root).resolve() if args.repo_root else REPO_ROOT

    # 1. Optional path scoping against diff base.
    if args.diff_base:
        changed = changed_files_since(repo_root, args.diff_base, env=env)
        should_run, matched = should_run_for_diff(changed)
        if not should_run:
            _say(f"[ui-smoothness] SKIP: no iOS UI files changed vs {args.diff_base}")
            return 0
        _say(f"[ui-smoothness] matched {len(matched)} iOS UI file(s) vs {args.diff_base}")

    thresholds = {
        "max_anchor_drift_pt": float(args.max_anchor_drift_pt),
        "max_flicker_events": int(args.max_flicker_events),
        "max_scroll_jumps": int(args.max_scroll_jumps),
        "max_blank_frames": int(args.max_blank_frames),
    }

    # 2. Clean-commit SHA pass-stamp lookup.
    cache_dir = resolve_cache_dir(args.cache_dir, env)
    now_ts = time.time()
    prune_stale_stamps(cache_dir, now_ts)
    git_state = resolve_git_state(repo_root, env=env)
    toolchain = resolve_xcode_toolchain(env)
    stamp_key: str | None = None
    stamp_payload: dict[str, Any] | None = None

    if not args.no_cache and git_state["is_clean"] and toolchain is not None:
        xcode_ver, sim_sdk = toolchain
        stamp_payload = build_stamp_payload(
            git_head=git_state["head_sha"],
            ios_tree_sha=git_state["ios_tree_sha"],
            gate_script_sha=file_sha256(Path(__file__).resolve()),
            watch_script_sha=file_sha256(SCRIPT_DIR / "sim-watch.py"),
            fixture_script_sha=file_sha256(SCRIPT_DIR / "ui-smoothness-fixture-host.py"),
            xcode_version=xcode_ver,
            simulator_sdk=sim_sdk,
            device=args.device,
            target_os=args.os,
            test_target=args.only_testing,
            thresholds=thresholds,
        )
        stamp_key = compute_stamp_key(stamp_payload)
        hit, age = read_valid_stamp(cache_dir, stamp_key, stamp_payload, now_ts)
        if hit is not None and age is not None:
            _say(
                f"[ui-smoothness] PASS (cached stamp {stamp_key[:12]} for {git_state['head_sha'][:10]}, "
                f"age {_format_age(age)})"
            )
            return 0
        if age is not None:
            _say(f"[ui-smoothness] stamp expired (age {_format_age(age)}); re-running live verification")
    elif not args.no_cache and not git_state["is_clean"]:
        _say(f"[ui-smoothness] skipping stamp cache ({git_state['reason']}); running live verification")

    # 3. Prepare output & project paths.
    ios_dir = repo_root / "Clients" / "CantripIOS"
    project_path = ios_dir / "Hermes.xcodeproj"
    bundle_id = args.bundle_id or _resolve_bundle_id(ios_dir / "project.yml")

    if not args.skip_xcodegen:
        xcodegen = shutil.which("xcodegen") or "/opt/homebrew/bin/xcodegen"
        if Path(xcodegen).is_file():
            gen = subprocess.run([xcodegen, "generate"], cwd=ios_dir, env=env, capture_output=True, text=True, timeout=120)
            if gen.returncode != 0:
                raise UISmoothnessGateError(f"xcodegen generate failed: {(gen.stderr or gen.stdout).strip()}")

    if args.out:
        out_dir = Path(args.out).expanduser().resolve()
    else:
        stamp = time.strftime("%Y%m%d-%H%M%S")
        artifacts_root = Path.home() / ".cache" / "Cantrip" / "ui-smoothness-artifacts"
        out_dir = artifacts_root / stamp
        pruned = prune_artifact_builds(artifacts_root, keep=ARTIFACT_BUILDS_KEPT - 1)
        if pruned:
            _say(f"[ui-smoothness] removed {len(pruned)} old build folder(s) under {artifacts_root}")
    out_dir.mkdir(parents=True, exist_ok=True)
    watch_dir = out_dir / "watch"
    xcresult_path = out_dir / "smoothness.xcresult"
    if xcresult_path.exists():
        shutil.rmtree(xcresult_path)
    probe_path = out_dir / "smoothness-probe.json"
    probe_path.unlink(missing_ok=True)
    derived_data = Path(args.derived_data).expanduser().resolve() if args.derived_data else default_derived_data(out_dir, env)
    derived_data.mkdir(parents=True, exist_ok=True)

    started_at = time.time()
    fixture_proc: subprocess.Popen[str] | None = None

    with SimulatorLease(env, device=args.device, os_version=args.os) as udid:
        # 4. Build for testing BEFORE starting 60fps video capture so MP4 captures live UI execution only.
        _say(f"[ui-smoothness] building {args.scheme} for testing on {udid}…")
        build_cmd = [
            "xcodebuild",
            "-project",
            str(project_path),
            "-scheme",
            args.scheme,
            "-destination",
            f"id={udid}",
            "-derivedDataPath",
            str(derived_data),
            "SWIFT_OPTIMIZATION_LEVEL=-O",
            "build-for-testing",
        ]
        build_proc = subprocess.run(build_cmd, cwd=ios_dir, env=env, capture_output=True, text=True, timeout=600)
        if build_proc.returncode != 0:
            tail = "\n".join((build_proc.stdout + "\n" + build_proc.stderr).splitlines()[-40:])
            raise UISmoothnessGateError(f"xcodebuild build-for-testing failed ({build_proc.returncode}):\n{tail}")

        try:
            # Reset stale saved-server caches from prior simulator runs so UI test pairs cleanly
            # with the newly allocated loopback SSE fixture port every time.
            try:
                subprocess.run(
                    ["xcrun", "simctl", "uninstall", udid, bundle_id],
                    capture_output=True,
                    text=True,
                    env=env,
                    timeout=60,
                )
            except subprocess.TimeoutExpired:
                _say("[ui-smoothness] warning: simctl uninstall timed out; continuing")

            # 5. Start loopback SSE fixture host & run XCUITest under `sim-watch.py`.
            fixture_proc, fixture_info = _start_fixture_host(out_dir, env)
            _say(f"[ui-smoothness] loopback SSE fixture host ready at {fixture_info['url']}")

            test_env = env.copy()
            test_env["TEST_RUNNER_CANTRIP_UITEST_REMOTE_URL"] = fixture_info["url"]
            test_env["TEST_RUNNER_CANTRIP_UITEST_REMOTE_TOKEN"] = fixture_info["token"]
            test_env["TEST_RUNNER_CANTRIP_UITEST_SMOOTHNESS_OUTPUT"] = str(probe_path)
            test_env["TEST_RUNNER_CANTRIP_UITEST_THINKING_SCREENSHOT"] = str(out_dir / "thinking-single-mascot.png")

            watch_python = _resolve_watch_python(env)
            watch_cmd = [
                watch_python,
                str(SCRIPT_DIR / "sim-watch.py"),
                "run",
                "--udid",
                udid,
                "--out",
                str(watch_dir),
                "--max-seconds",
                str(UI_TEST_HANG_SECONDS),
                "--max-frozen-runs",
                str(FROZEN_RUNS_NOT_LIMITED),
                "--",
                "xcodebuild",
                "-project",
                str(project_path),
                "-scheme",
                args.scheme,
                "-destination",
                f"id={udid}",
                "-derivedDataPath",
                str(derived_data),
                f"-only-testing:{args.only_testing}",
                "-collect-test-diagnostics",
                "never",
                "-resultBundlePath",
                str(xcresult_path),
                "test-without-building",
            ]
            _say(f"[ui-smoothness] running {args.only_testing} under 60fps sim watch…")
            try:
                run_proc = subprocess.run(
                    watch_cmd, cwd=ios_dir, env=test_env, capture_output=True, text=True, timeout=UI_TEST_HANG_SECONDS + 180
                )
            except subprocess.TimeoutExpired as exc:
                raise UISmoothnessGateError(f"The UI test hung: it was still running after {exc.timeout:.0f} s") from exc
            (out_dir / "xcodebuild.log").write_text(
                (run_proc.stdout or "") + "\n--- STDERR ---\n" + (run_proc.stderr or ""),
                encoding="utf-8",
            )
            if run_proc.returncode == 124:
                raise UISmoothnessGateError(f"The UI test hung: stopped after {UI_TEST_HANG_SECONDS} s. Artifacts: {out_dir}")
            if run_proc.returncode != 0:
                tail = "\n".join(((run_proc.stdout or "") + "\n" + (run_proc.stderr or "")).splitlines()[-50:])
                raise UISmoothnessGateError(f"UI smoothness test run failed ({run_proc.returncode}):\n{tail}")
        finally:
            if fixture_proc is not None:
                fixture_proc.terminate()
                try:
                    fixture_proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    fixture_proc.kill()

        # 6. Verify executed pass counts via xcresulttool (rejects 0-test/skipped/build-only runs).
        summary = read_xcresult_summary(xcresult_path, env=env)
        counts = validate_xcresult_summary(summary, min_tests=args.min_tests)

        # 7. Read the in-app CADisplayLink + scroll-anchor probe.
        probe_metrics = _read_probe_json(probe_path, udid=udid, bundle_id=bundle_id, env=env)

        # 8. Read the sim-watch.py video anomaly report; the contact sheet must exist.
        watch_report_path = watch_dir / "report.json"
        contact_sheet_path = watch_dir / "contact-sheet.png"
        mp4_path = watch_dir / "recording.mp4"
        if not watch_report_path.is_file():
            raise UISmoothnessGateError(f"Missing sim watch report: {watch_report_path}")
        if not contact_sheet_path.is_file() or not mp4_path.is_file():
            raise UISmoothnessGateError(f"Missing sim watch visual artifacts in {watch_dir}")
        watch_report = json.loads(watch_report_path.read_text(encoding="utf-8"))
        _say(f"[ui-smoothness] {load_information(probe_metrics, watch_report)}")

        # 9. Everything that fails the gate, including new .ips crash reports.
        crashes = find_new_crash_reports(bundle_id, started_at, udid)
        all_violations = collect_violations(probe_metrics, watch_report, crashes, thresholds)
        if all_violations:
            raise UISmoothnessGateError(
                "iOS streaming UI gate FAILED:\n- " + "\n- ".join(all_violations)
                + f"\nArtifacts: {out_dir}"
            )

    # 10. Write clean-commit SHA pass stamp.
    result_summary = {
        "xcresult": counts,
        "probe": {
            "totalFrames": probe_metrics.get("totalFrames"),
            "hitchTimeRatioMsPerSec": probe_metrics.get("hitchTimeRatioMsPerSec"),
            "maxMainThreadStallMs": probe_metrics.get("maxMainThreadStallMs"),
            "maxStreamingAnchorDriftPt": probe_metrics.get("maxStreamingAnchorDriftPt"),
            "maxPrependAnchorDriftPt": probe_metrics.get("maxPrependAnchorDriftPt"),
            "unexpectedScrollReversals": probe_metrics.get("unexpectedScrollReversals"),
        },
        "watch": {
            "frame_count": watch_report.get("frame_count"),
            "duration_seconds": watch_report.get("duration_seconds"),
            "flicker_count": watch_report.get("flicker_count"),
            "scroll_jump_count": watch_report.get("scroll_jump_count"),
            "scroll_reversal_count": watch_report.get("scroll_reversal_count"),
            "sustained_blank_count": watch_report.get("sustained_blank_count"),
            "active_frozen_run_count": watch_report.get("active_frozen_run_count"),
            "blank_frame_ratio": watch_report.get("blank_frame_ratio"),
        },
        "artifacts": {
            "dir": str(out_dir),
            "mp4": str(mp4_path),
            "contact_sheet": str(contact_sheet_path),
            "report": str(watch_report_path),
            "probe": str(probe_path),
        },
    }
    if not args.no_cache and stamp_key and stamp_payload and git_state["is_clean"]:
        write_pass_stamp(cache_dir, stamp_key, stamp_payload, time.time(), extra=result_summary)
        _say(f"[ui-smoothness] wrote pass stamp {stamp_key[:12]} for {git_state['head_sha'][:10]}")

    _say(
        f"[ui-smoothness] PASS: {counts['passed']}/{counts['total']} UI test(s) executed | "
        f"streamDrift={probe_metrics.get('maxStreamingAnchorDriftPt', 0):.2f}pt | "
        f"prependDrift={probe_metrics.get('maxPrependAnchorDriftPt', 0):.2f}pt | "
        f"flickers={watch_report.get('flicker_count', 0)} | "
        f"jumps={watch_report.get('scroll_jump_count', 0)} | "
        f"reversals={watch_report.get('scroll_reversal_count', 0)} | "
        f"sustainedBlanks={watch_report.get('sustained_blank_count', 0)} | "
        f"crashes=0 | "
        f"contact_sheet={contact_sheet_path}"
    )
    return 0


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description="Path-scoped iOS live SSE streaming UI gate.")
    p.add_argument("--repo-root", default="")
    p.add_argument("--diff-base", default="", help="Skip gate cleanly when no iOS UI files changed vs this git ref.")
    p.add_argument("--device", default="iPhone Duo")
    p.add_argument("--os", default="")
    p.add_argument("--scheme", default="HermesUITests")
    p.add_argument("--bundle-id", default="")
    p.add_argument("--only-testing", default=DEFAULT_TEST_TARGET)
    p.add_argument("--min-tests", type=int, default=1)
    p.add_argument("--out", default="", help="Artifact directory for MP4, contact sheet, JSON reports, xcresult.")
    p.add_argument("--derived-data", default="", help="Optional shared DerivedData path to speed repeat runs.")
    p.add_argument("--cache-dir", default="")
    p.add_argument("--no-cache", action="store_true")
    p.add_argument("--skip-xcodegen", action="store_true")
    p.add_argument("--max-anchor-drift-pt", type=float, default=DEFAULT_MAX_ANCHOR_DRIFT_PT)
    p.add_argument("--max-flicker-events", type=int, default=DEFAULT_MAX_FLICKER_EVENTS)
    p.add_argument("--max-scroll-jumps", type=int, default=DEFAULT_MAX_SCROLL_JUMPS)
    p.add_argument("--max-blank-frames", type=int, default=DEFAULT_MAX_BLANK_FRAMES)
    return p


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        return run_gate(args)
    except UISmoothnessGateError as exc:
        print(f"[ui-smoothness] ERROR: {exc}", file=sys.stderr, flush=True)
        return 1


if __name__ == "__main__":
    sys.exit(main())
