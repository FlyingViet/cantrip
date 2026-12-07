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


def pick_available_iphone(simctl_json: str, prefer_duo: bool = False) -> tuple[str, str, bool]:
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
        return pick_available_iphone(simctl_json, prefer_duo=False)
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
    def __init__(self, env: dict[str, str], device: str = "iPhone"):
        self.env = env
        self.device = device
        self.cantrip = find_cantrip_binary()
        self.udid: str | None = None
        self.lease_id: str | None = None
        self.was_booted = False

    def __enter__(self) -> str:
        if self.cantrip:
            proc = subprocess.run(
                [str(self.cantrip), "sim", "acquire", "--device", self.device],
                capture_output=True, text=True, env=self.env, timeout=180,
            )
            if proc.returncode != 0 and self.device != "iPhone":
                print(f"[launch-check] {self.device} unavailable, falling back to iPhone", flush=True)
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
            print(f"[launch-check] leased simulator {self.udid} ({self.device})", flush=True)
        else:
            proc = subprocess.run(
                ["xcrun", "simctl", "list", "devices", "available", "-j"],
                capture_output=True, text=True, env=self.env, timeout=30,
            )
            if proc.returncode != 0:
                raise LaunchCheckError(f"simctl list failed: {proc.stderr.strip()}")
            self.udid, name, self.was_booted = pick_available_iphone(proc.stdout, prefer_duo=("Duo" in self.device))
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
    ap.add_argument("--device", default="iPhone", help="Simulator pool device kind (e.g. 'iPhone' or 'iPhone Duo').")
    ap.add_argument("--audit-archive", default="", help="Optional .xcarchive path to audit Release arm64 SwiftUI stack frames.")
    args = ap.parse_args()

    cwd = Path(args.cwd).resolve()
    env = os.environ.copy()
    dd = Path(tempfile.mkdtemp(prefix="cantrip-launch-check-"))
    try:
        if args.audit_archive:
            audit_archive_stack_frames(Path(args.audit_archive).resolve(), env)
        with SimulatorLease(env, device=args.device) as udid:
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
