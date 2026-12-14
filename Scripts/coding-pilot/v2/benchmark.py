"""Offline by default. Requires explicit live opt-in and the existing ChatGPT-only preflight."""

import argparse
import fcntl
import json
import os
import random
import shutil
import subprocess
import tempfile
import time
from pathlib import Path

from build import bundle, check_binaries
from fixtures_v2 import HERE, ROOT, SCRATCH, controls, environment, grade, materialize, pilot, run_bounded, snapshot
from workload import SMOKE, TASKS, reference

ARMS = ("native", "original", "improved")
STATE = SCRATCH / "results.json"
SEED = 710321
RESERVE = 20 * 1024**3


def schedule():
    rng = random.Random(SEED)
    # Within each split, every task sees each arm in each position once.
    for holdout in (False, True):
        tasks = [t for t in TASKS if t.holdout == holdout]
        rng.shuffle(tasks)
        starts = {t: (i % 3, 1 if i % 2 else -1) for i, t in enumerate(tasks)}
        for trial in range(1, 4):
            rng.shuffle(tasks)
            for task in tasks:
                start, direction = starts[task]
                for position in range(3):
                    yield task, trial, ARMS[(start + trial - 1 + direction * position) % 3]


def metadata():
    historical = json.loads((HERE.parent / "results.json").read_text())["config"]
    live = pilot.metadata()
    if any(live[k] != historical[k] for k in ("model", "effort", "codexSHA256", "seconds", "config")):
        raise RuntimeError("Historical Codex model, binary, permissions or effort pin mismatch")
    sources = [HERE / f for f in ("workload.py", "fixtures_v2.py", "build.py", "benchmark.py")]
    sources.extend(HERE.parent / f for f in ("run.py", "fixtures.py", "cases.py"))
    return dict(schema=2, seed=SEED, bundles=check_binaries(),
                **{k: live[k] for k in ("model", "effort", "seconds", "provider", "codex", "codexSHA256",
                                        "python", "macOS", "arch", "driverPython", "swift")},
                sources={str(p.relative_to(ROOT)): pilot.digest(p.read_bytes()) for p in sources},
                design={t.name: dict(holdout=t.holdout, scenario=t.scenario, family=t.family,
                                     snapshot=pilot.digest(pilot.encoded([snapshot(t), t.plan()])),
                                     grader=pilot.digest(pilot.encoded(t.private()))) for t in TASKS},
                order=[f"{t.name}/{i}/{a}" for t, i, a in schedule()])


def bridge(home, arm, control=False):
    env = dict(environment(home), CANTRIP_V2="subscription-only", PILOT_CODEX=str(pilot.CODEX),
               PILOT_ARM="control" if control else arm)
    command = [pilot.XCTEST, "-XCTest", "DuplexVoiceTests.BenchmarkV2XCTests/testIsolatedTrial", bundle(arm)]
    start = time.monotonic()
    try:
        code, _ = run_bounded(command, home, env, pilot.SECONDS)
    except subprocess.TimeoutExpired:
        return dict(status="timeout", ms=pilot.SECONDS*1000, turns=[], gates=[], checksMS=[])
    ms = round(1000 * (time.monotonic()-start))
    file = home / "result.json"
    if code or not file.is_file():
        raise RuntimeError(f"XCTest bridge failure ({code})")
    result = json.loads(file.read_bytes())
    file.unlink()
    result["ms"] = ms
    return result


def preflight():
    controls()
    check_binaries()
    task = TASKS[0]
    with tempfile.TemporaryDirectory(dir=SCRATCH) as folder:
        home = Path(folder)
        work = materialize(home, task)
        pilot.isolate(home, environment(home))
        engine, output = reference(task.family, task.view)
        (work / "engine.py").write_text(engine)
        for arm, expected in [("original", "passed"), ("improved", "failed"), ("improved", "passed")]:
            if arm == "improved" and expected == "passed":
                (work / "output.py").write_text(output)
            result = bridge(home, arm, control=True)
            if result["gates"] != [expected]:
                raise RuntimeError(f"Expected {arm} control {expected}, got {result['gates']}")
    print("Public example mutant: original missed, improved detected; fixed solution accepted. Isolation passed.", flush=True)


def attempt(task, trial, arm):
    if shutil.disk_usage(ROOT).free < RESERVE:
        raise RuntimeError("Disk reserve reached")
    with tempfile.TemporaryDirectory(dir=SCRATCH) as folder:
        home = Path(folder)
        work = materialize(home, task)
        env = environment(home)
        pilot.isolate(home, env)
        pilot.subscription(home, env)
        result = bridge(home, arm)
        status = result["status"]
        if status not in ("complete", "timeout", "unchecked-action"):
            raise RuntimeError("Unscored infrastructure: " + status)
        turns = result["turns"]
        failures = []
        if status == "complete":
            if len(turns) < 2 or result["serverStarts"] != 1 or any(t["calls"] < 1 for t in turns):
                raise RuntimeError("Missing usage, lost conversation, or incomplete turn sequence")
            if task.plan()["compact"] != bool(result.get("compact")):
                raise RuntimeError("Compaction protocol mismatch")
            if sum(t["approvals"] for t in turns):
                failures.append("approval")
            if task.plan()["steer"] and not turns[1]["steered"]:
                failures.append("steering")
            failures.extend(grade(work, task))
            if result["gates"][-1:] == ["failed"]:
                failures.append("public-gate")
        else:
            failures.append(status)
        before = home / "pre-repair"
        initial = grade(before, task) if before.is_dir() else list(failures)
        samples = turns + ([result["compact"]] if result.get("compact") else [])
        totals = {k: sum(t[k] for t in samples) if samples else None
                  for k in ("input", "output", "cached", "tools", "requests", "backendMS", "toolMS")}
        if result.get("compact") and not result["compact"]["calls"]:
            for k in ("input", "output", "cached"):
                totals[k] = None
        return dict(result, **totals, task=task.name, trial=trial, arm=arm, interventions=0,
                    repairMS=sum(t["backendMS"] for t in turns[2:]) if turns else None,
                    verificationMS=sum(result["checksMS"]) if turns else None,
                    firstTokenMS=turns[0].get("firstTokenMS") if turns else None,
                    claimed=bool(turns and turns[-1]["claimed"]), failures=failures, passed=not failures,
                    preFailures=initial, repairs=max(0, len(turns)-2))


def validate(state, meta):
    if state["config"] != meta:
        raise RuntimeError("Pinned environment changed; resume refused")
    for name, order in [("smoke", [f"{SMOKE.name}/0/{a}" for a in ARMS]), ("rows", meta["order"])]:
        rows = state[name]
        if len(rows) > len(order) or [f"{r['task']}/{r['trial']}/{r['arm']}" for r in rows] != order[:len(rows)]:
            raise RuntimeError("Checkpoint order/length mismatch")
        if any(r["passed"] != (not r["failures"]) for r in rows):
            raise RuntimeError("Checkpoint outcome mismatch")


def run(mode, path, resume_pending=False):
    preflight()
    if mode == "controls":
        return
    meta = metadata()
    state = json.loads(path.read_text()) if path.exists() else dict(config=meta, rows=[], smoke=[], infra=[])
    validate(state, meta)
    if state.get("pending"):
        if not resume_pending:
            raise RuntimeError("Unfinished attempt may have consumed subscription. Inspect before --resume-pending")
        state["infra"].append(dict(key=state.pop("pending"), reason="interrupted"))
    pilot.save(path, state)
    for phase, plan in (("smoke", [(SMOKE, 0, arm) for arm in ARMS]), ("rows", list(schedule()))):
        rows = state[phase]
        for task, trial, arm in plan[len(rows):]:
            key = f"{task.name}/{trial}/{arm}"
            state["pending"] = key
            pilot.save(path, state)
            print(f"{phase} {len(rows)+1}/{len(plan)} {key}", flush=True)
            try:
                row = attempt(task, trial, arm)
            except (OSError, ValueError, RuntimeError, TimeoutError, subprocess.SubprocessError) as exc:
                reason = str(exc) if isinstance(exc, RuntimeError) else type(exc).__name__
                state["infra"].append(dict(key=key, reason=reason[:160]))
                del state["pending"]
                pilot.save(path, state)
                raise
            rows.append(row)
            del state["pending"]
            pilot.save(path, state)
            print(f"completed {len(rows)} · {row['ms']} ms · {'pass' if row['passed'] else 'fail'}", flush=True)
        if phase == "smoke":
            if not all(r["passed"] and r["tools"] and (r["arm"] == "native" or r["gates"][-1:] == ["passed"])
                       for r in rows):
                raise RuntimeError("Smoke failed; refusing scored inference")
            if mode == "smoke":
                return


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=["controls", "smoke", "run"])
    parser.add_argument("--subscription-only", action="store_true")
    parser.add_argument("--checkpoint", type=Path, default=STATE)
    parser.add_argument("--resume-pending", action="store_true")
    args = parser.parse_args()
    if args.mode != "controls" and not args.subscription_only:
        parser.error("Live attempts require --subscription-only")
    os.umask(0o077)
    SCRATCH.mkdir(parents=True, exist_ok=True)
    with (SCRATCH / "lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        run(args.mode, args.checkpoint, args.resume_pending)
