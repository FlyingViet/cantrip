#!/usr/bin/env python3
"""Release simulator launch smoke check for Cantrip iOS targets.

Builds the given Xcode scheme in Release (-O) for an iOS simulator using the active
DEVELOPER_DIR, installs and launches it, and asserts the process stays alive for at
least N seconds with zero new crash reports (.ips).

Leases a simulator through Cantrip's simulator pool when available (never calls
`simctl create/clone/delete/erase`), or uses an existing available iPhone simulator.
"""
from __future__ import annotations

import argparse
import json
import os
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

DIAGNOSTIC_REPORTS = Path.home() / "Library" / "Logs" / "DiagnosticReports"


class LaunchCheckError(RuntimeError):
    pass


def find_cantrip_binary() -> Path | None:
    env_bin = os.environ.get("CANTRIP_BIN", "").strip()
    candidates = [
        Path(env_bin) if env_bin else None,
        Path(__file__).resolve().parent.parent / "Cantrip.app/Contents/MacOS/Cantrip",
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


def pick_available_iphone(simctl_json: str) -> tuple[str, str, bool]:
    data = json.loads(simctl_json)
    candidates = []
    for runtime_id, devs in (data.get("devices") or {}).items():
        if "iOS" not in runtime_id:
            continue
        ver = [int(x) for x in re.findall(r"\d+", runtime_id)]
        for dev in devs:
            if not dev.get("isAvailable", True):
                continue
            name = dev.get("name", "")
            if "iPhone" not in name or "Duo" in name:
                continue
            booted = dev.get("state") == "Booted"
            candidates.append((ver, 0 if not booted else -1, name, dev["udid"], booted))
    if not candidates:
        raise LaunchCheckError("No available iPhone simulator found")
    candidates.sort(key=lambda c: (c[0], c[1], c[2]), reverse=True)
    _, _, name, udid, booted = candidates[0]
    return udid, name, booted


class SimulatorLease:
    def __init__(self, env: dict[str, str]):
        self.env = env
        self.cantrip = find_cantrip_binary()
        self.udid: str | None = None
        self.lease_id: str | None = None
        self.was_booted = False

    def __enter__(self) -> str:
        if self.cantrip:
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
            print(f"[launch-check] leased simulator {self.udid}", flush=True)
        else:
            proc = subprocess.run(
                ["xcrun", "simctl", "list", "devices", "available", "-j"],
                capture_output=True, text=True, env=self.env, timeout=30,
            )
            if proc.returncode != 0:
                raise LaunchCheckError(f"simctl list failed: {proc.stderr.strip()}")
            self.udid, name, self.was_booted = pick_available_iphone(proc.stdout)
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


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--cwd", default=".")
    ap.add_argument("--project", required=True)
    ap.add_argument("--scheme", required=True)
    ap.add_argument("--bundle-id", required=True)
    ap.add_argument("--configuration", default="Release")
    ap.add_argument("--stay-alive", type=float, default=6.0)
    args = ap.parse_args()

    cwd = Path(args.cwd).resolve()
    env = os.environ.copy()
    dd = Path(tempfile.mkdtemp(prefix="cantrip-launch-check-"))
    try:
        with SimulatorLease(env) as udid:
            cmd = [
                "xcodebuild",
                "-project", args.project,
                "-scheme", args.scheme,
                "-configuration", args.configuration,
                "-destination", f"id={udid}",
                "-derivedDataPath", str(dd),
                "ONLY_ACTIVE_ARCH=YES",
                "CODE_SIGN_IDENTITY=-",
                "CODE_SIGN_STYLE=Manual",
                "DEVELOPMENT_TEAM=",
                "CODE_SIGN_ENTITLEMENTS=",
                "build",
            ]
            print(f"[launch-check] building {args.scheme} [{args.configuration}] for simulator {udid}…", flush=True)
            t0 = time.time()
            build = subprocess.run(cmd, cwd=cwd, env=env, capture_output=True, text=True, timeout=600)
            if build.returncode != 0:
                tail = "\n".join(((build.stdout or "") + "\n" + (build.stderr or "")).splitlines()[-30:])
                raise LaunchCheckError(f"Simulator {args.configuration} build failed ({build.returncode}):\n{tail}")

            products = dd / "Build" / "Products" / f"{args.configuration}-iphonesimulator"
            app_path = find_app_bundle(products, args.bundle_id)
            inst = subprocess.run(
                ["xcrun", "simctl", "install", udid, str(app_path)],
                env=env, capture_output=True, text=True, timeout=120,
            )
            if inst.returncode != 0:
                raise LaunchCheckError(f"simctl install failed: {(inst.stderr or inst.stdout).strip()}")

            try:
                started = time.time()
                launch = subprocess.run(
                    ["xcrun", "simctl", "launch", "--terminate-running-process", udid, args.bundle_id],
                    env=env, capture_output=True, text=True, timeout=60,
                )
                if launch.returncode != 0:
                    raise LaunchCheckError(f"simctl launch failed ({launch.returncode}): {(launch.stderr or launch.stdout).strip()}")
                pid = parse_launched_pid((launch.stdout or "") + "\n" + (launch.stderr or ""), args.bundle_id)

                deadline = started + args.stay_alive
                died_at = None
                while time.time() < deadline:
                    if not pid_alive(pid):
                        died_at = time.time() - started
                        break
                    time.sleep(min(0.5, max(0.05, deadline - time.time())))

                alive = died_at is None and pid_alive(pid)
                if not alive:
                    time.sleep(1.5)
                crashes = find_new_crash_reports(args.bundle_id, started)
                if not alive or crashes:
                    parts = []
                    if not alive:
                        elapsed = died_at if died_at is not None else (time.time() - started)
                        parts.append(f"{args.bundle_id} (PID {pid}) exited/crashed after {elapsed:.1f}s")
                    if crashes:
                        parts.append(summarize_ips(crashes[0]))
                    raise LaunchCheckError("\n".join(parts))
                print(
                    f"[launch-check] PASS: {args.bundle_id} [{args.configuration}] stayed alive for {args.stay_alive:.0f}s "
                    f"(PID {pid}, total {time.time() - t0:.0f}s)",
                    flush=True,
                )
            finally:
                subprocess.run(["xcrun", "simctl", "terminate", udid, args.bundle_id], capture_output=True, text=True, env=env, timeout=30)
                subprocess.run(["xcrun", "simctl", "uninstall", udid, args.bundle_id], capture_output=True, text=True, env=env, timeout=30)
    except LaunchCheckError as exc:
        print(f"::error::Release launch check failed:\n{exc}", file=sys.stderr)
        sys.exit(1)
    finally:
        shutil.rmtree(dd, ignore_errors=True)


if __name__ == "__main__":
    main()
