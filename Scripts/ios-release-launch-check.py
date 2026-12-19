#!/usr/bin/env python3
"""Release simulator launch smoke check for Cantrip iOS targets.

Builds the given Xcode scheme in Release (-O) for an iOS simulator using the active
DEVELOPER_DIR, installs and launches it, and asserts the process stays alive for at
least N seconds with zero new crash reports (.ips).

Leases a simulator through Cantrip's simulator pool when available (never calls
`simctl create/clone/delete/erase`), or uses an existing available iPhone simulator.

On a clean git working tree, records a SHA-256 keyed pass stamp (24h TTL, >7d
auto-prune) under `$CANTRIP_LAUNCH_CHECK_CACHE_DIR` or
`~/.cache/cantrip/launch-check-stamps/` so subsequent runs on the exact same commit,
scheme, device/OS, Xcode toolchain, launch flags, and script contents can skip the
duplicate simulator build and boot. `--audit-archive` ALWAYS executes on the supplied
`.xcarchive` even on a simulator pass-stamp hit.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import math
import os
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Callable, Sequence

DIAGNOSTIC_REPORTS = Path.home() / "Library" / "Logs" / "DiagnosticReports"
STAMP_SCHEMA_VERSION = 1
STAMP_TTL_SECONDS = 24 * 60 * 60
STAMP_PRUNE_AGE_SECONDS = 7 * 24 * 60 * 60
CACHE_DIR_ENV_VAR = "CANTRIP_LAUNCH_CHECK_CACHE_DIR"


class LaunchCheckError(RuntimeError):
    pass


class GitState:
    __slots__ = ("in_repo", "repo_root", "head_sha", "is_clean", "reason")

    def __init__(
        self,
        in_repo: bool,
        repo_root: Path | None = None,
        head_sha: str = "",
        is_clean: bool = False,
        reason: str = "",
    ) -> None:
        self.in_repo = in_repo
        self.repo_root = repo_root
        self.head_sha = head_sha
        self.is_clean = is_clean
        self.reason = reason


class StampHit:
    __slots__ = ("key", "path", "git_head", "created_at", "age_seconds", "payload")

    def __init__(
        self,
        key: str,
        path: Path,
        git_head: str,
        created_at: float,
        age_seconds: float,
        payload: dict[str, object],
    ) -> None:
        self.key = key
        self.path = path
        self.git_head = git_head
        self.created_at = created_at
        self.age_seconds = age_seconds
        self.payload = payload


class LaunchCheckResult:
    __slots__ = (
        "cached",
        "audited_archive",
        "stamp_key",
        "stamp_written",
        "stamp_age_seconds",
        "git_head",
        "resolved_device",
    )

    def __init__(
        self,
        cached: bool,
        audited_archive: bool,
        stamp_key: str | None = None,
        stamp_written: bool = False,
        stamp_age_seconds: float | None = None,
        git_head: str | None = None,
        resolved_device: str = "",
    ) -> None:
        self.cached = cached
        self.audited_archive = audited_archive
        self.stamp_key = stamp_key
        self.stamp_written = stamp_written
        self.stamp_age_seconds = stamp_age_seconds
        self.git_head = git_head
        self.resolved_device = resolved_device


def _default_say(msg: str) -> None:
    print(msg, flush=True)


def format_age(seconds: float) -> str:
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
    return base / ".cache" / "cantrip" / "launch-check-stamps"


def compute_script_sha256(script_path: Path | None = None) -> str:
    target = (script_path or Path(__file__)).resolve()
    return hashlib.sha256(target.read_bytes()).hexdigest()


def resolve_git_state(
    cwd: Path,
    env: dict[str, str],
    run_cmd: Callable[..., subprocess.CompletedProcess] = subprocess.run,
) -> GitState:
    try:
        top = run_cmd(
            ["git", "rev-parse", "--show-toplevel"],
            cwd=cwd,
            env=env,
            capture_output=True,
            text=True,
            timeout=15,
        )
        if top.returncode != 0 or not (top.stdout or "").strip():
            return GitState(in_repo=False, reason="not inside a git repository")
        repo_root = Path(top.stdout.strip()).resolve()

        head = run_cmd(
            ["git", "rev-parse", "HEAD"],
            cwd=cwd,
            env=env,
            capture_output=True,
            text=True,
            timeout=15,
        )
        head_sha = (head.stdout or "").strip()
        if head.returncode != 0 or not head_sha:
            return GitState(in_repo=False, reason="unable to resolve git HEAD")

        status = run_cmd(
            ["git", "status", "--porcelain", "--untracked-files=normal"],
            cwd=cwd,
            env=env,
            capture_output=True,
            text=True,
            timeout=30,
        )
        if status.returncode != 0:
            return GitState(in_repo=False, reason="git status failed")
        is_clean = (status.stdout or "").strip() == ""
        return GitState(
            in_repo=True,
            repo_root=repo_root,
            head_sha=head_sha,
            is_clean=is_clean,
            reason="" if is_clean else "dirty git working tree",
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        return GitState(in_repo=False, reason=f"git unavailable: {exc}")


def normalize_project_path(cwd: Path, project: str, repo_root: Path | None) -> str | None:
    if repo_root is None:
        return None
    proj_abs = (cwd / project).resolve()
    try:
        return proj_abs.relative_to(repo_root.resolve()).as_posix()
    except ValueError:
        return None


def resolve_xcode_toolchain(
    env: dict[str, str],
    run_cmd: Callable[..., subprocess.CompletedProcess] = subprocess.run,
) -> tuple[str, str] | None:
    try:
        ver_proc = run_cmd(
            ["xcodebuild", "-version"],
            env=env,
            capture_output=True,
            text=True,
            timeout=30,
        )
        if ver_proc.returncode != 0:
            return None
        xcode_version = "\n".join(
            line.strip() for line in (ver_proc.stdout or "").splitlines() if line.strip()
        )
        if not xcode_version:
            return None

        sdk_proc = run_cmd(
            ["xcrun", "--sdk", "iphonesimulator", "--show-sdk-version"],
            env=env,
            capture_output=True,
            text=True,
            timeout=30,
        )
        simulator_sdk = (sdk_proc.stdout or "").strip() if sdk_proc.returncode == 0 else ""
        return xcode_version, simulator_sdk
    except (OSError, subprocess.TimeoutExpired):
        return None


def build_stamp_payload(
    *,
    git_head: str,
    project: str,
    scheme: str,
    configuration: str,
    bundle_id: str,
    device: str,
    target_os: str,
    simulator_sdk: str,
    xcode_version: str,
    stay_alive: float,
    launch_args: Sequence[str],
    script_sha256: str,
) -> dict[str, object]:
    return {
        "schema_version": STAMP_SCHEMA_VERSION,
        "git_head": git_head,
        "project": project,
        "scheme": scheme,
        "configuration": configuration,
        "bundle_id": bundle_id,
        "device": device,
        "os": target_os,
        "simulator_sdk": simulator_sdk,
        "xcode_version": xcode_version,
        "stay_alive": float(stay_alive),
        "launch_args": list(launch_args),
        "script_sha256": script_sha256,
    }


def compute_stamp_key(payload: dict[str, object]) -> str:
    canonical = json.dumps(
        payload,
        sort_keys=True,
        separators=(",", ":"),
        ensure_ascii=True,
        allow_nan=False,
    )
    return hashlib.sha256(canonical.encode("utf-8")).hexdigest()


def _valid_timestamp(value: object) -> float | None:
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return None
    ts = float(value)
    return ts if math.isfinite(ts) else None


def prune_old_stamps(
    cache_dir: Path,
    now_ts: float,
    max_age_seconds: float = STAMP_PRUNE_AGE_SECONDS,
) -> int:
    if not cache_dir.is_dir():
        return 0
    pruned = 0
    try:
        entries = list(cache_dir.iterdir())
    except OSError:
        return 0

    for entry in entries:
        try:
            if entry.is_symlink() or not entry.is_file():
                continue
            if entry.name.endswith(".json"):
                age: float | None = None
                try:
                    raw = json.loads(entry.read_text(encoding="utf-8"))
                    if isinstance(raw, dict):
                        created = _valid_timestamp(raw.get("created_at"))
                        if created is not None:
                            age = now_ts - created
                except Exception:
                    age = None
                if age is None:
                    age = now_ts - entry.stat().st_mtime
                if age > max_age_seconds:
                    entry.unlink(missing_ok=True)
                    pruned += 1
            elif entry.name.startswith(".") and entry.name.endswith(".tmp"):
                if now_ts - entry.stat().st_mtime > max_age_seconds:
                    entry.unlink(missing_ok=True)
                    pruned += 1
        except OSError:
            continue
    return pruned


MAX_STAMP_FILE_BYTES = 65536


def read_valid_stamp(
    cache_dir: Path,
    key: str,
    expected_payload: dict[str, object],
    now_ts: float,
    ttl_seconds: float = STAMP_TTL_SECONDS,
) -> tuple[StampHit | None, float | None]:
    """Reads and validates a pass stamp.

    Returns (StampHit, None) on a valid unexpired hit, (None, expired_age) if a
    matching stamp exists but has exceeded ttl_seconds, or (None, None) otherwise.
    """
    stamp_path = cache_dir / f"{key}.json"
    if not stamp_path.is_file() or stamp_path.is_symlink():
        return None, None
    try:
        if stamp_path.stat().st_size > MAX_STAMP_FILE_BYTES:
            return None, None
        data = json.loads(stamp_path.read_text(encoding="utf-8"))
    except Exception:
        return None, None
    if not isinstance(data, dict):
        return None, None
    if data.get("key") != key:
        return None, None
    for field, expected_val in expected_payload.items():
        actual_val = data.get(field)
        if isinstance(actual_val, bool) != isinstance(expected_val, bool):
            return None, None
        if actual_val != expected_val:
            return None, None

    created_at = _valid_timestamp(data.get("created_at"))
    if created_at is None:
        return None, None
    age = now_ts - created_at
    if age < -60.0:
        return None, None
    clamped_age = max(0.0, age)
    if clamped_age > ttl_seconds:
        return None, clamped_age

    return (
        StampHit(
            key=key,
            path=stamp_path,
            git_head=str(expected_payload["git_head"]),
            created_at=created_at,
            age_seconds=clamped_age,
            payload=data,
        ),
        None,
    )


def write_pass_stamp(
    cache_dir: Path,
    key: str,
    payload: dict[str, object],
    now_ts: float,
) -> Path:
    cache_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
    record = dict(payload)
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
            try:
                tmp_path.unlink(missing_ok=True)
            except OSError:
                pass
        raise


def primary_checkout(repo: Path, env: dict[str, str] | None = None) -> Path | None:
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


def find_cantrip_binary(env: dict[str, str] | None = None) -> Path | None:
    """The Cantrip binary that leases simulators. `CANTRIP_BIN` (set by Cantrip's gate runner)
    is a promise of a lease: when it names nothing runnable the check stops instead of picking a
    simulator some other run may be using."""
    src_env = env if env is not None else os.environ
    env_bin = src_env.get("CANTRIP_BIN", "").strip()
    if env_bin:
        path = Path(env_bin)
        if path.is_file() and os.access(path, os.X_OK):
            return path
        raise LaunchCheckError(f"CANTRIP_BIN={env_bin} is not runnable, so no simulator can be leased")
    repo = Path(__file__).resolve().parent.parent
    primary = primary_checkout(repo, env)
    candidates = [
        repo / "Cantrip.app/Contents/MacOS/Cantrip",
        primary / "Cantrip.app/Contents/MacOS/Cantrip" if primary and primary != repo else None,
        Path("/Applications/Cantrip.app/Contents/MacOS/Cantrip"),
    ]
    for path in candidates:
        if path and path.is_file() and os.access(path, os.X_OK):
            return path
    return None


def pid_alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


def parse_launched_pid(output: str, bundle_id: str) -> int:
    m = re.search(rf"{re.escape(bundle_id)}:\s*(\d+)", output or "")
    if not m:
        raise LaunchCheckError(
            f"Could not parse launched PID for {bundle_id}: {(output or '').strip()[-300:]}"
        )
    return int(m.group(1))


def find_app_bundle(products_dir: Path, bundle_id: str) -> Path:
    if not products_dir.is_dir():
        raise LaunchCheckError(f"Simulator products folder not found: {products_dir}")
    for app in sorted(products_dir.glob("*.app")):
        plist_path = app / "Info.plist"
        if not plist_path.is_file():
            continue
        try:
            info = plistlib.loads(plist_path.read_bytes())
        except Exception:
            continue
        if info.get("CFBundleIdentifier") == bundle_id:
            return app
    raise LaunchCheckError(f"No .app with CFBundleIdentifier={bundle_id} in {products_dir}")


def find_new_crash_reports(bundle_id: str, since_ts: float) -> list[Path]:
    if not DIAGNOSTIC_REPORTS.is_dir():
        return []
    hits = []
    for path in DIAGNOSTIC_REPORTS.glob("*.ips"):
        try:
            st = path.stat()
            if st.st_mtime < since_ts - 2.0:
                continue
            with path.open("r", errors="replace") as f:
                hdr = json.loads(f.readline())
            if hdr.get("bundleID") == bundle_id:
                hits.append((st.st_mtime, path))
        except Exception:
            continue
    hits.sort(reverse=True)
    return [p for _, p in hits]


def summarize_ips(path: Path) -> str:
    try:
        raw = path.read_text(errors="replace")
        body = json.loads(raw[raw.index("\n") + 1:])
        exc = body.get("exception") or {}
        term = body.get("termination") or {}
        lines = [
            f"crash report: {path.name}",
            f"exception: {exc.get('type', '?')} ({exc.get('signal', '?')}) {exc.get('subtype', '')}".strip(),
        ]
        if term.get("indicator"):
            lines.append(f"termination: {term['indicator']}")
        idx = body.get("faultingThread")
        threads = body.get("threads") or []
        used = body.get("usedImages") or []
        if isinstance(idx, int) and 0 <= idx < len(threads):
            lines.append(f"faulting thread {idx}:")
            for frame in (threads[idx].get("frames") or [])[:10]:
                img_idx = frame.get("imageIndex", -1)
                img = used[img_idx].get("name", "?") if 0 <= img_idx < len(used) else "?"
                sym = frame.get("symbol", "")
                src = frame.get("sourceFile", "")
                line = frame.get("sourceLine", "")
                loc = f" ({src}:{line})" if src else ""
                lines.append(f"  {img} {sym}{loc}".rstrip())
        return "\n".join(lines)
    except Exception as exc:
        return f"crash report: {path.name} (unparsed: {exc})"


def _runtime_matches_os(runtime_id: str, target_os: str) -> bool:
    want = [int(x) for x in re.findall(r"\d+", target_os)]
    if not want:
        return True
    have = [int(x) for x in re.findall(r"\d+", runtime_id)]
    return have[:len(want)] == want


def _runtime_for_udid(simctl_json: str, udid: str) -> str:
    try:
        data = json.loads(simctl_json)
        for runtime_id, devs in (data.get("devices") or {}).items():
            for dev in devs:
                if dev.get("udid") == udid:
                    return runtime_id
    except Exception:
        pass
    return ""


def pick_available_iphone(
    simctl_json: str,
    prefer_duo: bool = False,
    target_os: str = "",
) -> tuple[str, str, bool]:
    data = json.loads(simctl_json)
    candidates = []
    for runtime_id, devs in (data.get("devices") or {}).items():
        if "iOS" not in runtime_id:
            continue
        if target_os and not _runtime_matches_os(runtime_id, target_os):
            continue
        ver = [int(x) for x in re.findall(r"\d+", runtime_id)]
        for dev in devs:
            if not dev.get("isAvailable", True):
                continue
            name = dev.get("name", "")
            if "iPhone" not in name:
                continue
            is_duo = "Duo" in name
            if prefer_duo and not is_duo:
                continue
            if not prefer_duo and is_duo:
                continue
            booted = dev.get("state") == "Booted"
            candidates.append((ver, 0 if not booted else -1, name, dev["udid"], booted))
    if not candidates and prefer_duo:
        return pick_available_iphone(simctl_json, prefer_duo=False, target_os=target_os)
    if not candidates and target_os:
        return pick_available_iphone(simctl_json, prefer_duo=prefer_duo, target_os="")
    if not candidates:
        raise LaunchCheckError("No available iPhone simulator found")
    candidates.sort(key=lambda c: (c[0], c[1], c[2]), reverse=True)
    _, _, name, udid, booted = candidates[0]
    return udid, name, booted


# SwiftUI view symbols audited in Release arm64 binaries to prevent 1 MB physical-device
# stack overflows (`EXC_BAD_ACCESS` in `___chkstk_darwin`, which macOS Simulator's 8 MB stack hides).
STACK_AUDIT_SYMBOL_MARKERS = (
    "8ChatViewV",
    "18ChatNavigationViewV",
    "15DuoShellColumns",
    "20DuoSpaceOverlayLayer",
    "16FamiliarRootViewV",
    "15CantripHomeTabsV",
    "21CantripHomeSpacesViewV",
    "20CantripHomeTasksViewV",
)
MAX_RELEASE_DYNAMIC_ALLOCAS = 24
MAX_RELEASE_STATIC_STACK_BYTES = 16384


def analyze_arm64_disassembly_stack(disassembly: str) -> tuple[int, int, int]:
    """Returns (dynamic_allocas, max_static_sub_sp_bytes, chkstk_calls) from arm64 objdump output."""
    chkstks = disassembly.count("___chkstk_darwin")
    subs = [int(m.group(1), 16) for m in re.finditer(r"sub\s+sp,\s+sp,\s+#0x([0-9a-f]+)", disassembly)]
    max_sub = max(subs) if subs else 0
    allocas = len(re.findall(r"ldr\s+x9,\s+\[x\d+,\s+#0x40\]", disassembly))
    return allocas, max_sub, chkstks


def audit_archive_stack_frames(
    archive_path: Path,
    env: dict[str, str],
    max_allocas: int = MAX_RELEASE_DYNAMIC_ALLOCAS,
    max_static_bytes: int = MAX_RELEASE_STATIC_STACK_BYTES,
) -> None:
    """Audits Release arm64 SwiftUI view functions in an `.xcarchive` for 1 MB iOS stack safety."""
    apps = sorted((archive_path / "Products" / "Applications").glob("*.app"))
    if not apps:
        raise LaunchCheckError(f"No .app found inside archive {archive_path}")
    app = apps[0]
    exec_name = plistlib.loads((app / "Info.plist").read_bytes()).get("CFBundleExecutable", app.stem)
    binary = app / exec_name
    dsym = archive_path / "dSYMs" / f"{app.name}.dSYM" / "Contents" / "Resources" / "DWARF" / exec_name
    if not binary.is_file() or not dsym.is_file():
        raise LaunchCheckError(f"Missing binary or dSYM for stack audit: {binary} / {dsym}")

    nm = subprocess.run(["nm", "-n", str(dsym)], env=env, capture_output=True, text=True, timeout=60)
    if nm.returncode != 0:
        raise LaunchCheckError(f"nm failed on {dsym}: {nm.stderr.strip()}")

    syms: list[tuple[int, str]] = []
    for line in nm.stdout.splitlines():
        parts = line.split()
        if len(parts) >= 3 and len(parts[0]) >= 8:
            try:
                syms.append((int(parts[0], 16), parts[2]))
            except ValueError:
                continue

    violations: list[str] = []
    checked = 0
    for i, (addr, name) in enumerate(syms):
        if not any(marker in name for marker in STACK_AUDIT_SYMBOL_MARKERS):
            continue
        end = syms[i + 1][0] if i + 1 < len(syms) else addr + 256
        if not (0 < end - addr < 200_000):
            continue
        checked += 1
        dis = subprocess.run(
            ["xcrun", "objdump", "-d", f"--start-address={hex(addr)}", f"--stop-address={hex(end)}", str(binary)],
            env=env,
            capture_output=True,
            text=True,
            timeout=30,
        )
        if dis.returncode != 0:
            continue
        allocas, max_sub, chkstks = analyze_arm64_disassembly_stack(dis.stdout)
        if allocas > max_allocas or max_sub > max_static_bytes or chkstks > 0:
            dem = subprocess.run(["xcrun", "swift-demangle", name], env=env, capture_output=True, text=True)
            label = (dem.stdout.strip() or name)[:140]
            violations.append(
                f"  allocas={allocas} (max {max_allocas}), static_sub={max_sub}B (max {max_static_bytes}B), chkstk={chkstks}: {label}"
            )

    if violations:
        raise LaunchCheckError(
            "Release arm64 SwiftUI stack safety audit failed (risk of 1 MB main-thread stack overflow on physical iOS devices):\n"
            + "\n".join(violations[:12])
            + "\nExtract chained modal/observer modifiers into shallow ViewModifier structs or child views."
        )
    print(f"[launch-check] PASS: Release arm64 stack audit ({checked} SwiftUI view functions clean)", flush=True)


class SimulatorLease:
    def __init__(self, env: dict[str, str], device: str = "iPhone", os_version: str = ""):
        self.env = env
        self.device = device
        self.os_version = os_version.strip()
        self.resolved_device = device
        self.resolved_os = self.os_version
        self.cantrip = find_cantrip_binary(env)
        self.udid: str | None = None
        self.lease_id: str | None = None
        self.was_booted = False

    def __enter__(self) -> str:
        if self.cantrip:
            acquire_cmd = [str(self.cantrip), "sim", "acquire", "--device", self.device]
            if self.os_version:
                acquire_cmd += ["--os", self.os_version]
            proc = subprocess.run(
                acquire_cmd,
                capture_output=True, text=True, env=self.env, timeout=180,
            )
            if proc.returncode != 0 and self.device != "iPhone":
                print(f"[launch-check] {self.device} unavailable, falling back to iPhone", flush=True)
                self.resolved_device = "iPhone"
                self.resolved_os = ""
                proc = subprocess.run(
                    [str(self.cantrip), "sim", "acquire", "--device", "iPhone"],
                    capture_output=True, text=True, env=self.env, timeout=180,
                )
            if proc.returncode != 0:
                raise LaunchCheckError(
                    f"Cantrip sim acquire failed ({proc.returncode}): {(proc.stderr or proc.stdout).strip()}"
                )
            lines = [ln.strip() for ln in (proc.stdout or "").splitlines() if ln.strip()]
            if not lines:
                raise LaunchCheckError("Cantrip sim acquire returned no UDID")
            self.udid = lines[-1]
            m = re.search(r"sim release\s+([A-Za-z0-9_-]+)", (proc.stderr or "") + "\n" + (proc.stdout or ""))
            self.lease_id = m.group(1) if m else None
            print(f"[launch-check] leased simulator {self.udid} ({self.resolved_device})", flush=True)
        else:
            proc = subprocess.run(
                ["xcrun", "simctl", "list", "devices", "available", "-j"],
                capture_output=True, text=True, env=self.env, timeout=30,
            )
            if proc.returncode != 0:
                raise LaunchCheckError(f"simctl list failed: {proc.stderr.strip()}")
            self.udid, name, self.was_booted = pick_available_iphone(
                proc.stdout,
                prefer_duo=("Duo" in self.device),
                target_os=self.os_version,
            )
            if "Duo" in self.device and "Duo" not in name:
                self.resolved_device = "iPhone"
            if self.os_version:
                runtime_id = _runtime_for_udid(proc.stdout, self.udid)
                if not runtime_id or not _runtime_matches_os(runtime_id, self.os_version):
                    self.resolved_os = ""
            print(f"[launch-check] using simulator {name} ({self.udid})", flush=True)

        subprocess.run(["xcrun", "simctl", "boot", self.udid], capture_output=True, text=True, env=self.env, timeout=60)
        boot = subprocess.run(
            ["xcrun", "simctl", "bootstatus", self.udid, "-b"],
            capture_output=True, text=True, env=self.env, timeout=120,
        )
        if boot.returncode != 0:
            raise LaunchCheckError(f"Simulator {self.udid} failed to boot: {(boot.stderr or boot.stdout).strip()}")
        return self.udid

    def __exit__(self, exc_type, exc, tb) -> None:
        if self.cantrip:
            cmd = [str(self.cantrip), "sim", "release"] + ([self.lease_id] if self.lease_id else [])
            subprocess.run(cmd, capture_output=True, text=True, env=self.env, timeout=60)
        elif self.udid and not self.was_booted:
            subprocess.run(["xcrun", "simctl", "shutdown", self.udid], capture_output=True, text=True, env=self.env, timeout=60)


def run_simulator_smoke_check(
    *,
    cwd: Path,
    project: str,
    scheme: str,
    bundle_id: str,
    configuration: str,
    stay_alive: float,
    device: str,
    target_os: str,
    launch_args: Sequence[str],
    env: dict[str, str],
    say: Callable[[str], None] = _default_say,
) -> tuple[str, str]:
    # Cantrip's gate runner gives each repository one cache folder that outlives the run, so the
    # Release build is incremental; anywhere else the build folder is temporary.
    gate_cache = env.get("CANTRIP_GATE_CACHE_DIR", "").strip()
    keep_build = bool(gate_cache) and Path(gate_cache).is_absolute()
    if keep_build:
        dd = Path(gate_cache) / "launch-check-DerivedData"
        dd.mkdir(parents=True, exist_ok=True)
    else:
        dd = Path(tempfile.mkdtemp(prefix="cantrip-launch-check-"))
    try:
        lease = SimulatorLease(env, device=device, os_version=target_os)
        with lease as udid:
            cmd = [
                "xcodebuild",
                "-project", project,
                "-scheme", scheme,
                "-configuration", configuration,
                "-destination", f"id={udid}",
                "-derivedDataPath", str(dd),
                "ONLY_ACTIVE_ARCH=YES",
                "CODE_SIGN_IDENTITY=-",
                "CODE_SIGN_STYLE=Manual",
                "DEVELOPMENT_TEAM=",
                "CODE_SIGN_ENTITLEMENTS=",
                "build",
            ]
            say(f"[launch-check] building {scheme} [{configuration}] for simulator {udid}…")
            t0 = time.time()
            build = subprocess.run(cmd, cwd=cwd, env=env, capture_output=True, text=True, timeout=600)
            if build.returncode != 0:
                tail = "\n".join(((build.stdout or "") + "\n" + (build.stderr or "")).splitlines()[-30:])
                raise LaunchCheckError(f"Simulator {configuration} build failed ({build.returncode}):\n{tail}")

            products = dd / "Build" / "Products" / f"{configuration}-iphonesimulator"
            app_path = find_app_bundle(products, bundle_id)
            inst = subprocess.run(
                ["xcrun", "simctl", "install", udid, str(app_path)],
                env=env, capture_output=True, text=True, timeout=120,
            )
            if inst.returncode != 0:
                raise LaunchCheckError(f"simctl install failed: {(inst.stderr or inst.stdout).strip()}")

            try:
                started = time.time()
                launch_cmd = [
                    "xcrun", "simctl", "launch", "--terminate-running-process", udid, bundle_id,
                    *list(launch_args),
                ]
                launch = subprocess.run(
                    launch_cmd,
                    env=env, capture_output=True, text=True, timeout=60,
                )
                if launch.returncode != 0:
                    raise LaunchCheckError(f"simctl launch failed ({launch.returncode}): {(launch.stderr or launch.stdout).strip()}")
                pid = parse_launched_pid((launch.stdout or "") + "\n" + (launch.stderr or ""), bundle_id)

                deadline = started + stay_alive
                died_at = None
                while time.time() < deadline:
                    if not pid_alive(pid):
                        died_at = time.time() - started
                        break
                    time.sleep(min(0.5, max(0.05, deadline - time.time())))

                alive = died_at is None and pid_alive(pid)
                if not alive:
                    time.sleep(1.5)
                crashes = find_new_crash_reports(bundle_id, started)
                if not alive or crashes:
                    parts = []
                    if not alive:
                        elapsed = died_at if died_at is not None else (time.time() - started)
                        parts.append(f"{bundle_id} (PID {pid}) exited/crashed after {elapsed:.1f}s")
                    if crashes:
                        parts.append(summarize_ips(crashes[0]))
                    raise LaunchCheckError("\n".join(parts))
                say(
                    f"[launch-check] PASS: {bundle_id} [{configuration}] stayed alive for {stay_alive:.0f}s "
                    f"(PID {pid}, total {time.time() - t0:.0f}s)"
                )
            finally:
                subprocess.run(["xcrun", "simctl", "terminate", udid, bundle_id], capture_output=True, text=True, env=env, timeout=30)
                subprocess.run(["xcrun", "simctl", "uninstall", udid, bundle_id], capture_output=True, text=True, env=env, timeout=30)
        return lease.resolved_device, lease.resolved_os
    finally:
        if not keep_build:
            shutil.rmtree(dd, ignore_errors=True)


def run_launch_check(
    *,
    cwd: Path,
    project: str,
    scheme: str,
    bundle_id: str,
    configuration: str = "Release",
    stay_alive: float = 6.0,
    device: str = "iPhone",
    target_os: str = "",
    launch_args: Sequence[str] = (),
    audit_archive: Path | None = None,
    no_cache: bool = False,
    force: bool = False,
    cache_dir: Path | None = None,
    env: dict[str, str] | None = None,
    script_path: Path | None = None,
    ttl_seconds: float = STAMP_TTL_SECONDS,
    prune_age_seconds: float = STAMP_PRUNE_AGE_SECONDS,
    now: Callable[[], float] = time.time,
    run_cmd: Callable[..., subprocess.CompletedProcess] = subprocess.run,
    audit_archive_fn: Callable[[Path, dict[str, str]], None] = audit_archive_stack_frames,
    simulator_runner: Callable[..., tuple[str, str]] | None = None,
    say: Callable[[str], None] = _default_say,
) -> LaunchCheckResult:
    run_env = env.copy() if env is not None else os.environ.copy()
    if not math.isfinite(stay_alive) or stay_alive < 0:
        raise LaunchCheckError(f"Invalid --stay-alive value: {stay_alive}")
    norm_os = target_os.strip()
    norm_launch_args = list(launch_args)

    # CRITICAL SAFETY INVARIANT: arm64 .xcarchive stack safety audit ALWAYS runs when
    # supplied, independent of any cached simulator pass stamp.
    audited_archive = False
    if audit_archive is not None:
        audit_archive_fn(audit_archive, run_env)
        audited_archive = True

    resolved_cache_dir = cache_dir if cache_dir is not None else resolve_cache_dir("", env=run_env)
    cache_eligible = False
    git_state: GitState | None = None
    xcode_version = ""
    simulator_sdk = ""
    norm_project: str | None = None
    script_sha256 = ""
    requested_payload: dict[str, object] | None = None
    requested_key: str | None = None

    if no_cache:
        say("[launch-check] pass-stamp cache disabled (--no-cache)")
    else:
        git_state = resolve_git_state(cwd, run_env, run_cmd=run_cmd)
        if not git_state.in_repo or not git_state.is_clean:
            say(f"[launch-check] pass-stamp cache skipped: {git_state.reason}")
        else:
            norm_project = normalize_project_path(cwd, project, git_state.repo_root)
            if norm_project is None:
                say("[launch-check] pass-stamp cache skipped: project is outside git repository")
            else:
                toolchain = resolve_xcode_toolchain(run_env, run_cmd=run_cmd)
                if toolchain is None:
                    say("[launch-check] pass-stamp cache skipped: unable to resolve Xcode version")
                else:
                    xcode_version, simulator_sdk = toolchain
                    script_sha256 = compute_script_sha256(script_path)
                    requested_payload = build_stamp_payload(
                        git_head=git_state.head_sha,
                        project=norm_project,
                        scheme=scheme,
                        configuration=configuration,
                        bundle_id=bundle_id,
                        device=device,
                        target_os=norm_os,
                        simulator_sdk=simulator_sdk,
                        xcode_version=xcode_version,
                        stay_alive=stay_alive,
                        launch_args=norm_launch_args,
                        script_sha256=script_sha256,
                    )
                    requested_key = compute_stamp_key(requested_payload)
                    cache_eligible = True

                    now_ts = now()
                    prune_old_stamps(resolved_cache_dir, now_ts, max_age_seconds=prune_age_seconds)

                    if force:
                        say("[launch-check] pass-stamp cache lookup bypassed (--force)")
                    else:
                        hit, expired_age = read_valid_stamp(
                            resolved_cache_dir,
                            requested_key,
                            requested_payload,
                            now_ts,
                            ttl_seconds=ttl_seconds,
                        )
                        if hit is not None:
                            short_sha = git_state.head_sha[:8]
                            say(
                                f"[launch-check] PASS (cached): {bundle_id} [{configuration}] on {device} "
                                f"matched clean-tree pass stamp for {short_sha} "
                                f"(age {format_age(hit.age_seconds)}, key {requested_key[:12]}); "
                                "skipping simulator build & boot"
                            )
                            return LaunchCheckResult(
                                cached=True,
                                audited_archive=audited_archive,
                                stamp_key=requested_key,
                                stamp_written=False,
                                stamp_age_seconds=hit.age_seconds,
                                git_head=git_state.head_sha,
                                resolved_device=device,
                            )
                        if expired_age is not None:
                            say(
                                f"[launch-check] pass stamp for {git_state.head_sha[:8]} expired "
                                f"(age {format_age(expired_age)} > {format_age(ttl_seconds)}); "
                                "running full simulator launch check"
                            )

    sim_fn = simulator_runner or run_simulator_smoke_check
    resolved_device, resolved_os = sim_fn(
        cwd=cwd,
        project=project,
        scheme=scheme,
        bundle_id=bundle_id,
        configuration=configuration,
        stay_alive=stay_alive,
        device=device,
        target_os=norm_os,
        launch_args=norm_launch_args,
        env=run_env,
        say=say,
    )

    stamp_written = False
    final_key = requested_key
    if cache_eligible and git_state is not None and norm_project is not None:
        post_git = resolve_git_state(cwd, run_env, run_cmd=run_cmd)
        if not post_git.in_repo or not post_git.is_clean or post_git.head_sha != git_state.head_sha:
            say("[launch-check] git working tree changed during check; skipping pass stamp write")
        else:
            write_payload = build_stamp_payload(
                git_head=git_state.head_sha,
                project=norm_project,
                scheme=scheme,
                configuration=configuration,
                bundle_id=bundle_id,
                device=resolved_device,
                target_os=resolved_os,
                simulator_sdk=simulator_sdk,
                xcode_version=xcode_version,
                stay_alive=stay_alive,
                launch_args=norm_launch_args,
                script_sha256=script_sha256,
            )
            final_key = compute_stamp_key(write_payload)
            try:
                write_pass_stamp(resolved_cache_dir, final_key, write_payload, now())
                stamp_written = True
                say(
                    f"[launch-check] recorded pass stamp for {git_state.head_sha[:8]} "
                    f"(device {resolved_device}, key {final_key[:12]})"
                )
            except OSError as exc:
                say(f"[launch-check] warning: could not write pass stamp: {exc}")

    return LaunchCheckResult(
        cached=False,
        audited_archive=audited_archive,
        stamp_key=final_key,
        stamp_written=stamp_written,
        stamp_age_seconds=None,
        git_head=git_state.head_sha if (git_state and git_state.in_repo) else None,
        resolved_device=resolved_device,
    )


def main(argv: Sequence[str] | None = None) -> None:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--cwd", default=".")
    ap.add_argument("--project", required=True)
    ap.add_argument("--scheme", required=True)
    ap.add_argument("--bundle-id", required=True)
    ap.add_argument("--configuration", default="Release")
    ap.add_argument("--stay-alive", type=float, default=6.0)
    ap.add_argument("--device", default="iPhone", help="Simulator pool device kind (e.g. 'iPhone' or 'iPhone Duo').")
    ap.add_argument("--os", dest="target_os", default="", help="Optional simulator OS version (e.g. '27.1').")
    ap.add_argument(
        "--launch-arg",
        action="append",
        default=[],
        dest="launch_args",
        help="Extra launch argument passed to `simctl launch` (repeatable).",
    )
    ap.add_argument("--audit-archive", default="", help="Optional .xcarchive path to audit Release arm64 SwiftUI stack frames.")
    ap.add_argument("--no-cache", action="store_true", help="Disable pass-stamp cache (neither read nor write stamps).")
    ap.add_argument(
        "--force",
        action="store_true",
        help="Bypass cached pass stamps and run a fresh simulator check (still refreshes stamp on clean pass unless --no-cache is set).",
    )
    ap.add_argument(
        "--cache-dir",
        default="",
        help="Override pass-stamp cache directory (defaults to $CANTRIP_LAUNCH_CHECK_CACHE_DIR or ~/.cache/cantrip/launch-check-stamps/).",
    )
    args = ap.parse_args(argv)

    cwd = Path(args.cwd).resolve()
    env = os.environ.copy()
    cache_dir = resolve_cache_dir(args.cache_dir, env=env)
    audit_archive = Path(args.audit_archive).resolve() if args.audit_archive else None
    try:
        run_launch_check(
            cwd=cwd,
            project=args.project,
            scheme=args.scheme,
            bundle_id=args.bundle_id,
            configuration=args.configuration,
            stay_alive=args.stay_alive,
            device=args.device,
            target_os=args.target_os.strip(),
            launch_args=args.launch_args,
            audit_archive=audit_archive,
            no_cache=args.no_cache,
            force=args.force,
            cache_dir=cache_dir,
            env=env,
        )
    except LaunchCheckError as exc:
        print(f"::error::Release launch check failed:\n{exc}", file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()
