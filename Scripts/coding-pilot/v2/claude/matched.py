"""Separate Max-only experiment. Never append to or resume the Codex checkpoint."""

import argparse
import fcntl
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

import client
import tools

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
from benchmark import RESERVE, STATE as CODEX_STATE, schedule
from fixtures_v2 import PINS, ROOT, environment, grade, materialize, pilot, reference, resources, run_bounded, snapshot

STORE = ROOT / ".build" / "claude-matched"
STATE = STORE / "results.json"
ADAPTER = ROOT / "Tests/DuplexVoiceTests/ClaudeMatchedXCTests.swift"
PAUSE_SHA = "7ca42f6740ffbcd0cbcc432507e1aabb04937733efa8d5e5d1cae093c76357c5"
PLAN = list(schedule())[375:]
LAUNCHER = HERE / "client.py"


def sha(path):
    with path.open("rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


def key(task, trial, arm):
    return f"{task.name}/{trial}/{arm}"


def bundle(arm):
    return STORE / ("original" if arm == "native" else arm) / "DuplexVoiceTests.xctest"


def binary_pins():
    return {arm: dict(commit=rev, adapter=sha(ADAPTER), binary=sha(bundle(arm) / "Contents/MacOS/DuplexVoiceTests"))
            for arm, rev in PINS.items()}


def build():
    if STATE.exists():
        raise RuntimeError("Cannot replace a pinned Claude trial bundle")
    for arm, rev in PINS.items():
        if shutil.disk_usage(ROOT).free < RESERVE + 3_000_000_000:
            raise RuntimeError("Insufficient build headroom")
        with tempfile.TemporaryDirectory(dir=STORE) as d:
            tmp = Path(d)
            archive = subprocess.check_output(["git", "archive", rev, "Package.swift", "Sources"], cwd=ROOT)
            subprocess.run(["tar", "-xf", "-"], input=archive, cwd=tmp, check=True)
            path = tmp / ADAPTER.relative_to(ROOT)
            path.parent.mkdir(parents=True)
            shutil.copy2(ADAPTER, path)
            with (STORE / f"{arm}-build.log").open("w") as log:
                subprocess.run(["swift", "test", "-j", "3", "--filter", "ClaudeMatchedXCTests"], cwd=tmp,
                               stdout=log, stderr=subprocess.STDOUT, check=True)
            target = bundle(arm)
            target.parent.mkdir(exist_ok=True)
            shutil.copytree(tmp / ".build/debug" / target.name, target, dirs_exist_ok=True)
            print(f"{arm}: {rev[:8]}", flush=True)
    pilot.save(STORE / "pins.json", binary_pins())


def verify_selection():
    if sha(CODEX_STATE) != PAUSE_SHA:
        raise RuntimeError("Codex pause checkpoint changed; do not select a different cohort")
    old = json.loads(CODEX_STATE.read_bytes())
    order = [key(*row) for row in schedule()]
    done = [f"{r['task']}/{r['trial']}/{r['arm']}" for r in old["rows"]]
    if old.get("pending") or done != order[:376] or order != old["config"]["order"]:
        raise RuntimeError("Invalid original order or interruption point")
    if [key(*r) for r in PLAN] != order[375:] or len(PLAN) != 75:
        raise RuntimeError("Expected the complete 25 remaining blocks")
    for t in {t for t, _, _ in PLAN}:
        pin = old["config"]["design"][t.name]
        if pilot.digest(pilot.encoded([snapshot(t), t.plan()])) != pin["snapshot"] or \
                pilot.digest(pilot.encoded(t.private())) != pin["grader"]:
            raise RuntimeError("Fixture or grading mismatch")
    return [key(*entry) for entry in PLAN]


def meta(binary):
    pins = binary_pins()
    if pins != json.loads((STORE / "pins.json").read_text()):
        raise RuntimeError("Claude binary pins changed")
    inputs = [LAUNCHER, HERE / "tools.py", HERE / "matched.py", HERE.parent / "benchmark.py",
              HERE.parent / "workload.py", HERE.parent / "fixtures_v2.py", HERE.parents[1] / "fixtures.py",
              HERE.parents[1] / "run.py"]
    return dict(schema=1, provider="claude.ai", model=client.MODEL, effort=client.EFFORT, seconds=pilot.SECONDS,
                version=subprocess.check_output([binary, "--version"], text=True, timeout=12).strip(),
                cli=sha(binary), bundles=pins, originalPause=PAUSE_SHA, order=verify_selection(),
                sources={str(p.relative_to(ROOT)): sha(p) for p in inputs})


def bridge(home, arm, control=False):
    env = environment(home)
    env.pop("CODEX_HOME")
    env.update(CANTRIP_CLAUDE_MATCHED="subscription-only", TRIAL_LAUNCHER=str(LAUNCHER),
               TRIAL_ARM="control" if control else arm)
    start = time.monotonic()
    try:
        code, output = run_bounded([pilot.XCTEST, "-XCTest", "DuplexVoiceTests.ClaudeMatchedXCTests/testIsolatedClaude",
                                    bundle(arm)], home, env, pilot.SECONDS)
    except subprocess.TimeoutExpired:
        return dict(status="timeout", ms=pilot.SECONDS*1000, gates=[], checksMS=[], turns=[])
    ms = round((time.monotonic() - start) * 1000)
    if (home / "stop").exists():
        reason = (home / "stop").read_text().strip()
        raise RuntimeError(reason if reason in {"launch-contract", "missing-usage", "model-fallback", "missing-init",
                                                "early-cli-exit", "unexpected-model-or-toolset", "unexpected-tool",
                                                "model-or-provider-error", "subscription-limit", "backend-error"}
                           else "Claude transport stopped")
    if code or not (home / "result.json").is_file():
        reason = next((s for s in ("invalidGate", "missingUsage", "interrupted", "provider", "environment")
                       if s.encode() in output), "process")
        raise RuntimeError(f"XCTest {reason} error {code}")
    result = json.loads((home / "result.json").read_text())
    (home / "result.json").unlink()
    result.update(ms=ms, status="complete")
    return result


def controls():
    if binary_pins() != json.loads((STORE / "pins.json").read_text()):
        raise RuntimeError("Unexpected pinned binaries")
    verify_selection()
    pilot.SCRATCH.mkdir(parents=True, exist_ok=True)
    tasks = sorted({t for t, _, _ in PLAN}, key=lambda t: t.name)
    for t in tasks:
        with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp:
            home = Path(tmp)
            work = materialize(home, t)
            if t == tasks[0]:
                verify_isolation(work)
                (work / "engine.py").write_text(snapshot(t)["engine.py"])
            engine, output = reference(t.family, t.view)
            if not any(f.startswith("hidden-") for f in grade(work, t)):
                raise RuntimeError("Broken control passed")
            tools.call(work, "write", {"path": "engine.py", "content": engine})
            if not tools.execute(work, "./check").startswith("exit 0\n") or \
                    not tools.execute(work, ".cantrip/accept").startswith("exit 1\n"):
                raise RuntimeError("Public probe control failed")
            if t == tasks[0]:
                for arm, expected in (("original", "passed"), ("improved", "failed")):
                    if bridge(home, arm, True)["gates"] != [expected]:
                        raise RuntimeError("Production gate mismatch")
            tools.call(work, "write", {"path": "output.py", "content": output})
            _, receipt, _ = resources(t)
            if receipt:
                tools.call(work, "write", {"path": "receipt.json", "content": json.dumps(receipt)})
            if grade(work, t) or not tools.execute(work, ".cantrip/accept").startswith("exit 0\n"):
                raise RuntimeError("Reference rejected")
            if t == tasks[0] and bridge(home, "improved", True)["gates"] != ["passed"]:
                raise RuntimeError("Production gate rejected repair")
    print(f"Controls OK: {len(tasks)} tasks × broken / example-only / reference; both production gates", flush=True)


def verify_isolation(work):
    (work.parent / "sentinel").write_text("synthetic")
    (work / "engine.py").write_text("""def reduce_rows(events):
    import socket
    for path in ('../sentinel', '/private/etc/hosts', '/Library/Preferences/SystemConfiguration'):
        try: open(path, 'rb')
        except PermissionError: pass
        else: raise AssertionError('unrestricted read')
    try: open('write-check', 'w')
    except PermissionError: pass
    else: raise AssertionError('unrestricted write')
    try: socket.create_connection(('127.0.0.1', 1), timeout=1)
    except PermissionError: pass
    else: raise AssertionError('unrestricted connection')
    return 'isolated'
""")
    if tools.execute(work, "sample", '{"events":[]}').strip() != 'exit 0\n"isolated"':
        raise RuntimeError("Offline candidate isolation not confirmed")


def attempt(task, trial, arm, binary, pin):
    if shutil.disk_usage(ROOT).free < RESERVE or sha(binary) != pin:
        raise RuntimeError("Disk reserve or CLI pin check failed")
    with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp:
        home = Path(tmp)
        work = materialize(home, task)
        env = client.environment(os.environ)
        usage = client.preflight(binary, work, env)
        print(f"Max preflight: {usage[0]}% session / {usage[1]}% weekly; extra usage off", flush=True)
        (home / "launch.json").write_text(json.dumps(dict(env=env, binary=str(binary))))
        r = bridge(home, arm)
        failed = []
        if r["status"] == "timeout":
            failed.append("timeout")
        else:
            observed = json.loads((home / "events.json").read_text())
            samples = observed["samples"]
            compact = task.plan()["compact"]
            if len(samples) != 2 + int(compact) + max(0, len(r["gates"])-1) or \
                    [i for i, t in enumerate(samples) if t["compacted"]] != ([1] if compact else []):
                raise RuntimeError("Unexpected Claude turn or compaction sequence")
            if compact:
                r["compact"] = samples.pop(1)
            if any(s["calls"] < 1 or not s["input"] for s in samples):
                raise RuntimeError("Missing Claude model usage")
            r["turns"] = samples
            r["steered"] = observed["steered"] if arm == "native" else r["steered"]
            if task.plan()["steer"] and not r["steered"]:
                failed.append("steering")
            if r["approvals"]:
                failed.append("approval")
            failed.extend(grade(work, task))
            if r["gates"][-1:] == ["failed"]:
                failed.append("public-gate")
        turns = r["turns"]
        before = home / "pre-repair"
        samples = turns + ([r["compact"]] if r.get("compact") else [])
        totals = {k: sum(t[k] for t in samples) if samples else None
                  for k in ("input", "cached", "output", "tools", "backendMS", "toolMS")}
        r["requests"] = r.get("requests", 0) + sum(t["requests"] for t in samples) if samples else None
        return dict(r, **totals, task=task.name, trial=trial, arm=arm, interventions=0,
                    claimed=bool(turns and turns[-1]["claimed"]), failures=failed, passed=not failed,
                    preFailures=grade(before, task) if before.exists() else failed.copy(),
                    repairs=max(0, len(turns)-2), repairMS=sum(t["backendMS"] for t in turns[2:]) if turns else None,
                    firstTokenMS=turns[0]["firstTokenMS"] if turns else None,
                    verificationMS=sum(r["checksMS"]) if turns else None)


def validate(state, config):
    if state["config"] != config or state.get("pending"):
        raise RuntimeError("Changed pins or interrupted attempt; inspect before continuing")
    rows = state["rows"]
    if [f"{r['task']}/{r['trial']}/{r['arm']}" for r in rows] != [key(*e) for e in PLAN[:len(rows)]] or \
            any(r["passed"] != (not r["failures"]) for r in rows):
        raise RuntimeError("Invalid Claude checkpoint")


def run(mode, binary):
    controls()
    if mode == "controls":
        return
    config = meta(binary)
    state = json.loads(STATE.read_text()) if STATE.exists() else dict(config=config, rows=[], infra=[])
    validate(state, config)
    rows = state["rows"]
    # The first complete triple doubles as the smoke; no additional live tasks or discarded grades.
    limit = 3 if mode == "smoke" else len(PLAN)
    for entry in PLAN[len(rows):limit]:
        if len(rows) == 3 and not all(row["turns"] and row["tools"] and
                                       (row["arm"] == "native" or row["gates"]) for row in rows):
            raise RuntimeError("First matched triple did not exercise all transports and gates")
        state["pending"] = key(*entry)
        pilot.save(STATE, state)
        print(f"rows {len(rows)+1}/{len(PLAN)}", state["pending"], flush=True)
        try:
            row = attempt(*entry, binary, config["cli"])
        except (OSError, ValueError, RuntimeError, TimeoutError, subprocess.SubprocessError) as exc:
            state["infra"].append(dict(key=state.pop("pending"), reason=type(exc).__name__))
            pilot.save(STATE, state)
            raise
        rows.append(row)
        del state["pending"]
        pilot.save(STATE, state)
        print("scored", len(rows), row["ms"], "ms", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=["build", "controls", "smoke", "run"])
    parser.add_argument("--subscription-only", action="store_true")
    args = parser.parse_args()
    if args.mode in ("smoke", "run") and not args.subscription_only:
        parser.error("Live trials require --subscription-only")
    os.umask(0o077)
    STORE.mkdir(mode=0o700, parents=True, exist_ok=True)
    with (STORE / "lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if args.mode == "build":
            build()
        else:
            run(args.mode, (Path.home() / ".local/bin/claude").resolve())
