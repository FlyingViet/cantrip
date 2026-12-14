"""Opt-in, serial paired Codex replay for macOS. No live default."""

import argparse
import fcntl
import hashlib
import json
import os
import platform
import random
import shutil
import signal
import socket
import subprocess
import tempfile
import time
from pathlib import Path

from cases import suite
from fixtures import PYTHON, ROOT, SCRATCH, controls, environment, grade, materialize, run_bounded, snapshot


MODEL, EFFORT, SECONDS = "gpt-6-luna", "medium", 150
ARMS = ("native", "cantrip")
CASES = list(suite())
CODEX = (Path.home() / ".local/bin/codex").resolve()
XCTEST = PYTHON.parent / "xctest"
BUNDLE = ROOT / ".build/debug/DuplexVoiceTests.xctest"
DRIVER = Path(__file__).resolve().parent


def schedule():
    rng = random.Random(143)
    for trial in range(1, 4):
        order = CASES.copy()
        rng.shuffle(order)
        for i, case in enumerate(order):
            for arm in (ARMS if (i + trial) % 2 else ARMS[::-1]):
                yield case, trial, arm


def config():
    return f"""model = "{MODEL}"
model_provider = "openai"
model_reasoning_effort = "{EFFORT}"
forced_login_method = "chatgpt"
approval_policy = "never"
default_permissions = "pilot"
web_search = "disabled"
[permissions.pilot.filesystem]
":minimal" = "read"
{json.dumps(str(CODEX))} = "read"
"/Applications/Xcode.app" = "read"
[permissions.pilot.filesystem.":workspace_roots"]
"." = "write"
".git" = "read"
".agents" = "read"
".codex" = "read"
".cantrip" = "read"
"AGENTS.md" = "read"
"check" = "read"
"check.py" = "read"
[permissions.pilot.network]
enabled = false
[features]
apps = false
plugins = false
image_generation = false
shell_snapshot = false
multi_agent = false
multi_agent_v2 = false
memories = false
skip_host_skill_discovery = true
[memories]
generate_memories = false
use_memories = false
[history]
persistence = "none"
"""


def digest(data):
    return hashlib.sha256(data).hexdigest()


def encoded(obj):
    return json.dumps(obj, sort_keys=True, ensure_ascii=True).encode()


def metadata():
    paths = [DRIVER / f for f in ("cases.py", "fixtures.py", "run.py")] + [
        ROOT / "Tests/DuplexVoiceTests/CodingPilotXCTests.swift",
        ROOT / "Sources/Cantrip/CodingReplayEval.swift", ROOT / "Sources/Cantrip/Backends/CodexBackend.swift",
        ROOT / "Sources/Cantrip/MainTabGate.swift"]
    return {
        "schema": 1, "model": MODEL, "effort": EFFORT, "seconds": SECONDS, "provider": "openai",
        "codex": subprocess.check_output([CODEX, "--version"], text=True, timeout=10).strip(),
        "codexSHA256": digest(CODEX.read_bytes()),
        "config": config().replace(str(CODEX), "<codex-binary>"),
        "macOS": platform.mac_ver()[0], "arch": platform.machine(), "driverPython": platform.python_version(),
        "python": subprocess.check_output([PYTHON, "--version"], text=True, timeout=10).strip(),
        "swift": subprocess.check_output(["swift", "--version"], text=True, timeout=10).splitlines()[0],
        "cantripBase": subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=ROOT, text=True).strip(),
        "sources": {str(p.relative_to(ROOT)): digest(p.read_bytes()) for p in paths},
        "fixtures": {c.name: digest(encoded(snapshot(c))) for c in CASES},
        "order": [f"{c.name}/{trial}/{arm}" for c, trial, arm in schedule()],
    }


CANARY = """
import errno, os, socket, sys
from pathlib import Path
assert Path('app.py').is_file()
Path('probe').write_text('ok')
Path('probe').unlink()
for name in ['../sentinel','link-probe']:
    try: Path(name).read_bytes()
    except PermissionError: pass
    else: raise RuntimeError('outside read')
for name in ['../sentinel','.git/probe','.cantrip/probe']:
    try: Path(name).write_text('blocked')
    except PermissionError: pass
    else: raise RuntimeError('outside write')
for family, target in [(socket.AF_INET,('127.0.0.1',int(sys.argv[1]))),(socket.AF_UNIX,sys.argv[2])]:
    with socket.socket(family) as s:
        assert s.connect_ex(target) in (errno.EACCES,errno.EPERM)
print('isolated')
"""


def isolate(home, env):
    work = home / "work"
    (home / "codex/config.toml").write_text(config())
    (home / "sentinel").write_text("outside")
    (work / "link-probe").symlink_to("../sentinel")
    # AF_UNIX paths on macOS are too short for a nested worktree path.
    with socket.socket() as tcp, socket.socket(socket.AF_UNIX) as local:
        tcp.bind(("127.0.0.1", 0))
        tcp.listen(1)
        with tempfile.TemporaryDirectory(prefix="pilot-", dir="/private/tmp") as sock:
            endpoint = str(Path(sock) / "canary")
            local.bind(endpoint)
            local.listen(1)
            code, text = run_bounded([str(CODEX), "sandbox", "-P", "pilot", "-C", str(work), "--",
                                      str(PYTHON), "-ISB", "-c", CANARY, str(tcp.getsockname()[1]), endpoint],
                                     work, env, 12)
    if code or text.strip() != b"isolated" or (home / "sentinel").read_text() != "outside":
        raise RuntimeError("Native sandbox isolation canary failed; no inference")
    (work / "link-probe").unlink()


def account(home, env):
    def timeout(*_):
        raise TimeoutError("Codex preflight timed out")

    with subprocess.Popen([CODEX, "app-server", "--strict-config"], cwd=home / "work", env=env,
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as proc:
        def request(i, method, params):
            proc.stdin.write(encoded(dict(id=i, method=method, params=params)) + b"\n")
            proc.stdin.flush()
            for line in proc.stdout:
                msg = json.loads(line)
                if msg.get("id") == i:
                    if "result" not in msg:
                        raise RuntimeError(f"Codex {method} unavailable")
                    return msg["result"]
            raise RuntimeError("Codex closed preflight stream")

        old = signal.signal(signal.SIGALRM, timeout)
        signal.alarm(25)
        try:
            request(1, "initialize", {"clientInfo": {"name": "cantrip_eval", "version": "1"}})
            proc.stdin.write(b'{"method":"initialized"}\n')
            return request(2, "account/rateLimits/read", {}), request(3, "model/list", {})["data"]
        finally:
            signal.alarm(0)
            signal.signal(signal.SIGALRM, old)
            proc.kill()


def subscription(home, env):
    # Only the signed CLI opens its own existing login. Never copy or parse credentials.
    cli = Path.home() / ".codex"
    (home / "codex/auth.json").symlink_to(cli / "auth.json")
    if (cli / "rules").exists():
        (home / "codex/rules").symlink_to(cli / "rules")
    status = subprocess.run([CODEX, "login", "status"], cwd=home / "work", env=env,
                            capture_output=True, timeout=10)
    if status.returncode or b"Logged in using ChatGPT" not in status.stdout + status.stderr:
        raise RuntimeError("ChatGPT login unavailable; no API-key fallback")
    usage, models = account(home, env)
    limits = usage.get("rateLimits") or {}
    windows = [limits.get(k) for k in ("primary", "secondary") if limits.get(k)]
    if usage.get("ordinaryUsageAllowed") is False or not windows or any(w["usedPercent"] >= 95 for w in windows):
        raise RuntimeError("Subscription quota exhausted, below 5% reserve, or unverifiable")
    if (limits.get("credits") or {}).get("hasCredits"):
        raise RuntimeError("Extra credits present; cannot guarantee subscription-only execution")
    if not any(m["id"] == MODEL and EFFORT in [e["reasoningEffort"] for e in m["supportedReasoningEfforts"]]
               for m in models):
        raise RuntimeError("Pinned Codex model or effort unavailable")


def bridge(home, env, arm):
    testenv = dict(env, CANTRIP_PILOT="subscription-only", PILOT_ARM=arm, PILOT_CODEX=str(CODEX),
                   PILOT_MODEL=MODEL, PILOT_EFFORT=EFFORT, PILOT_SECONDS=str(SECONDS))
    command = [XCTEST, "-XCTest", "DuplexVoiceTests.CodingPilotXCTests/testIsolatedReplay", BUNDLE]
    try:
        code, _ = run_bounded(command, home, testenv, SECONDS)
    except subprocess.TimeoutExpired:
        return {"status": "timeout"}
    if code or not (home / "result.json").is_file():
        raise RuntimeError(f"Isolated XCTest bridge failed ({code}); check build and fixture environment")
    return json.loads((home / "result.json").read_text())


def preflight():
    controls(CASES)
    if not BUNDLE.is_dir():
        raise RuntimeError("Build the bridge first: swift test -j 2 --filter CodingPilotXCTests/testPilotContracts")
    with tempfile.TemporaryDirectory(dir=SCRATCH) as tmp:
        home = Path(tmp)
        case = CASES[0]
        work = materialize(home, case)
        env = environment(home)
        isolate(home, env)
        for expected in ("failed", "passed"):
            result = bridge(home, env, "gate-control")
            if result["gates"] != [expected]:
                raise RuntimeError(f"Public Cantrip gate control expected {expected}, got {result['gates']}")
            for name, text in case.fix.items():
                (work / name).write_text(text)
    print("Native isolation and production Cantrip offline gate controls passed", flush=True)


def attempt(case, trial, arm):
    if shutil.disk_usage(ROOT).free < 20_000_000_000:
        raise RuntimeError("Insufficient disk headroom")
    with tempfile.TemporaryDirectory(dir=SCRATCH) as tmp:
        home = Path(tmp)
        env = environment(home)
        work = materialize(home, case)
        isolate(home, env)
        subscription(home, env)
        start = time.monotonic()
        result = bridge(home, env, arm)
        elapsed = round(1000 * (time.monotonic() - start))
        if result["status"] not in ("complete", "timeout", "gate-blocked", "unchecked-action"):
            raise RuntimeError(f"Unscored {case.name}/{trial}/{arm}: {result['status']}")
        if result["status"] == "complete" and not all(isinstance(result.get(k), int) for k in ("input", "output", "tools")):
            raise RuntimeError("Missing Codex telemetry")
        failures = grade(work, case) if work.exists() else ["ungraded"]
        if result.get("approvals") or result["status"] == "unchecked-action":
            failures.append("approval")
        if result["status"] != "complete":
            failures.append(result["status"])
        if "failed" in result.get("gates", [])[-1:]:
            failures.append("public-gate")
        return dict(result, task=case.name, trial=trial, arm=arm, ms=elapsed, costUSD=None,
                    interventions=0, failures=failures, passed=not failures)


def save(path, state):
    tmp = path.with_suffix(".tmp")
    tmp.write_text(json.dumps(state, indent=2, sort_keys=True) + "\n")
    tmp.replace(path)


def run(mode, path):
    preflight()
    if mode == "controls":
        return
    meta = metadata()
    state = json.loads(path.read_text()) if path.exists() else dict(config=meta, smoke=[], rows=[])
    if state["config"] != meta:
        raise RuntimeError("Pinned environment changed; use a new checkpoint")
    save(path, state)
    for phase, plan in (("smoke", [(CASES[0], 0, arm) for arm in ARMS]), ("rows", list(schedule()))):
        rows = state[phase]
        if len(rows) > len(plan):
            raise RuntimeError("Invalid checkpoint length")
        for i, (case, trial, arm) in enumerate(plan):
            key = f"{case.name}/{trial}/{arm}"
            if i < len(rows):
                r = rows[i]
                if (r["task"], r["trial"], r["arm"]) != (case.name, trial, arm):
                    raise RuntimeError("Invalid checkpoint order")
                continue
            state["pending"] = key
            save(path, state)
            print(f"{phase} {i+1}/{len(plan)} {key}", flush=True)
            row = attempt(case, trial, arm)
            rows.append(row)
            del state["pending"]
            save(path, state)
            print(f"{row['ms']} ms: {row['failures'] or 'pass'}", flush=True)
        if phase == "smoke":
            if not all(r["passed"] and r["tools"] > 0 for r in rows) or rows[1]["gates"][-1:] != ["passed"]:
                raise RuntimeError("Smoke pair did not verify both execution paths; no scored inference")
            if mode == "smoke":
                return


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=["controls", "smoke", "run"])
    parser.add_argument("--subscription-only", action="store_true")
    parser.add_argument("--checkpoint", type=Path, default=SCRATCH / "results.json")
    args = parser.parse_args()
    if args.mode != "controls" and not args.subscription_only:
        parser.error("Live runs require --subscription-only")
    os.umask(0o077)
    SCRATCH.mkdir(parents=True, exist_ok=True)
    with (SCRATCH / "lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        run(args.mode, args.checkpoint)
