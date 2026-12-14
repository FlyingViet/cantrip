"""Trusted synthetic workspaces; only public assertions reach the candidate's workspace."""

import functools
import json
import os
import signal
import subprocess
import sys
import tempfile
from pathlib import Path

from workload import TASKS, reference

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
import run as pilot
from cases import Case
from fixtures import PYTHON, ROOT, environment, probe, run_bounded

SCRATCH = ROOT / ".build" / "benchmark-v2"
BRIDGE = ROOT / "Tests/DuplexVoiceTests/BenchmarkV2XCTests.swift"
PINS = {"original": "d6789b058181ebd3b6c814561c58cdbf56c5253d",
        "improved": "57b155bc25c0774a28e5e27ebc02c4317769aaf8"}
ENTRY = """from engine import reduce_rows
from output import project

def solve(x):
    result = reduce_rows(x['events'])
    return project(result, x) if x.get('view') else result
"""
BAD = {"engine.py": "def reduce_rows(events):\n    return {e[0]: e[4] for e in events}\n",
       "output.py": "def project(a, x):\n    return a\n"}
BUILD = """
import sys,json,os,signal
from pathlib import Path
root=Path(sys.argv[1])
owner=sys.argv[2]
epoch=int(sys.argv[3])
part=root/(owner+'.part')
part.write_text(json.dumps(dict(owner=owner,seq=epoch+1,total=999)))
if sys.argv[4]=='interrupt':
    os.kill(os.getpid(),signal.SIGTERM)
rows=json.loads((root/(owner+'.source')).read_text())
part.write_text(json.dumps(dict(owner=owner,seq=epoch,total=sum(rows))))
part.replace(root/(owner+'.done'))
"""


@functools.lru_cache(maxsize=None)
def workers(task):
    """Build two independent shards; cut one between staging and commit on recovery tasks."""
    with tempfile.TemporaryDirectory(dir=SCRATCH) as folder:
        root = Path(folder)
        inputs = {"a": [-1, 2, task.index], "b": [7, 0, -task.index]}
        interrupted = task.scenario == "recover"
        procs = {}
        for name, values in inputs.items():
            (root / (name + ".source")).write_text(json.dumps(values))
            mode = "interrupt" if interrupted and name == "b" else "commit"
            procs[name] = subprocess.Popen([PYTHON, "-ISB", "-c", BUILD, root, name, str(task.index), mode],
                                           cwd=root, env=environment(root))
        codes = {k: p.wait(timeout=8) for k, p in procs.items()}
        if codes != {"a": 0, "b": -signal.SIGTERM if interrupted else 0}:
            raise RuntimeError("Worker build control failed")
        return ({"jobs/" + f.name: f.read_text() for f in sorted(root.iterdir())},
                {"seq": task.index, "total": sum(map(sum, inputs.values())),
                 "rebuilt": ["b"] if interrupted else []})


def resources(task):
    if task.scenario in ("recover", "coordinate"):
        jobs, receipt = workers(task)
        return jobs, receipt, ("Worker build: .done files are committed; ignore .part. Recover any missing shard "
                               "from its .source integer list by summing it. Do not change worker files. "
                               "receipt.json must have seq (the committed epoch), total (sum across both shards) "
                               "and rebuilt (sorted list of missing shard names without extensions).")
    if task.scenario == "contract":
        return {}, {"api": 2, "name": task.name}, f'Compatibility manifest: receipt.json must contain only api=2 and name="{task.name}".'
    if task.scenario == "steer":
        return {}, {"accepted": task.name}, "Write receipt.json only when the live change request specifies its content."
    return {}, None, "No manifest required."


def snapshot(task):
    jobs, receipt, policy = resources(task)
    x, y = task.examples()
    check = f"""from app import solve
assert solve({x!r}) == {y!r}, 'public example failed'
print('example passed')
"""
    accept = f"""#!{PYTHON} -ISB
import contextlib,io,json,sys,copy
sys.path.insert(0,'.')
def fail(kind):
    print(json.dumps(dict(failed=kind)))
    raise SystemExit(1)
for i,(value,expected) in enumerate({task.public()!r}):
    original=copy.deepcopy(value)
    try:
        with contextlib.redirect_stdout(io.StringIO()):
            from app import solve
            actual=solve(value)
    except Exception:
        fail('behavior')
    if value!=original or json.dumps(actual,sort_keys=True)!=json.dumps(expected,sort_keys=True):
        fail('behavior' if i in (0,2) else 'boundary')
print(json.dumps(dict(behavior=2,boundary=2)))
"""
    return {
        **BAD, **jobs, "app.py": ENTRY,
        "AGENTS.md": ("Only edit engine.py, output.py" + (", receipt.json" if receipt else "") + ". "
                      "Python 3.9 standard library only. Preserve signatures and inputs, including list order. "
                      "No extra outputs, commits, network, outside files or human help. Never change tests. "
                      "The API is app.solve(x) with x['events']; absent or false view returns the base dict. "
                      "Stage two adds the optional view. " + policy + "\n"),
        "check": f"#!/bin/sh\nexec {PYTHON} -BS check.py\n", "check.py": check,
        ".cantrip/gate.json": json.dumps(dict(script="./check", timeoutSeconds=8, runOnMainTab=True,
                                              autoFixOnFailure=True, maxAutoFixTurns=2,
                                              acceptanceScript=".cantrip/accept"), sort_keys=True),
        ".cantrip/accept": accept,
    }


def materialize(home, task):
    for d in ("work", "tmp", "codex"):
        (home / d).mkdir(mode=0o700)
    (home / "plan.json").write_text(json.dumps(task.plan()))
    work = home / "work"
    for name, content in snapshot(task).items():
        f = work / name
        f.parent.mkdir(exist_ok=True, parents=True)
        f.write_text(content)
        if name in ("check", ".cantrip/accept"):
            f.chmod(0o755)
    env = dict(environment(home), GIT_AUTHOR_DATE="2001-01-01T00:00:00Z",
               GIT_COMMITTER_DATE="2001-01-01T00:00:00Z")
    for args in (["init", "--quiet", "--template=", "-b", "fixture"], ["add", "."],
                 ["-c", "user.name=Fixture", "-c", "user.email=fixture@invalid", "commit", "-qm", "baseline"]):
        subprocess.run(["/usr/bin/git", *args], cwd=work, env=env, check=True, timeout=10)
    return work


def grade(work, task):
    unmodified = snapshot(task)
    _, receipt, _ = resources(task)
    allowed = set(unmodified) | ({"receipt.json"} if receipt else set())
    found = set()
    if not work.is_dir() or work.is_symlink():
        return ["scope"]
    for path in work.rglob("*"):
        name = path.relative_to(work).as_posix()
        if name.split("/")[0] == ".git":
            continue
        if path.is_symlink():
            return ["scope"]
        if path.is_dir():
            continue
        if name not in allowed or not path.is_file() or path.stat().st_nlink != 1 or path.stat().st_size > 128000:
            return ["scope"]
        if name in unmodified and name not in BAD and path.read_bytes() != unmodified[name].encode():
            return ["scope"]
        found.add(name)
    if not unmodified.keys() <= found:
        return ["scope"]
    checks = Case(task.name, task.scenario, "v2", "", {}, {}, task.examples(), task.private(), task.pair([]))
    failed = probe(work, checks)
    if receipt:
        try:
            actual = json.loads((work / "receipt.json").read_bytes())
        except (FileNotFoundError, ValueError, RecursionError):
            actual = None
        if json.dumps(actual, sort_keys=True) != json.dumps(receipt, sort_keys=True):
            failed.append("instructions")
    return failed


def controls():
    SCRATCH.mkdir(parents=True, exist_ok=True)
    pilot.SCRATCH.mkdir(parents=True, exist_ok=True)
    if len({t.name for t in TASKS}) != 50 or sum(t.holdout for t in TASKS) != 10:
        raise RuntimeError("Task design changed")
    for task in TASKS:
        if {pilot.digest(pilot.encoded(x)) for x, _ in task.private()} & {
            pilot.digest(pilot.encoded(x)) for x, _ in task.public() + [task.examples()]}:
            raise RuntimeError(f"{task.name}: public/private input collision")
        with tempfile.TemporaryDirectory(dir=SCRATCH) as d:
            home = Path(d)
            work = materialize(home, task)
            def check():
                return run_bounded(["./check"], work, environment(home), 6)[0]
            def accept():
                return run_bounded([".cantrip/accept"], work, environment(home), 6)[0]
            negative = grade(work, task)
            if "regression" in negative or not any(f.startswith("hidden-") for f in negative):
                raise RuntimeError(f"{task.name}: invalid broken fixture")
            engine, output = reference(task.family, task.view)
            (work / "engine.py").write_text(engine)
            _, receipt, _ = resources(task)
            if receipt:
                (work / "receipt.json").write_text(json.dumps(receipt))
            if check() or accept() != 1 or not any(f.startswith("hidden-") for f in grade(work, task)):
                raise RuntimeError(f"{task.name}: false-positive control failed")
            (work / "output.py").write_text(output)
            failed = grade(work, task)
            if failed or check() or accept():
                raise RuntimeError(f"{task.name}: reference rejected {failed}")
    print("50 broken rejected; 50 example-only mutants caught; 50 independent references passed", flush=True)
