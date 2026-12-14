"""Fixture materialization and offline evaluation. Never import candidate code here."""

import json
import os
import resource
import signal
import subprocess
import tempfile
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
PYTHON = Path("/Applications/Xcode.app/Contents/Developer/usr/bin/python3")
SCRATCH = ROOT / ".build" / "coding-pilot"


def environment(home):
    return {
        "HOME": str(home), "CFFIXED_USER_HOME": str(home), "CODEX_HOME": str(home / "codex"),
        "TMPDIR": str(home / "tmp"), "SHELL": "/bin/sh", "LC_ALL": "en_US.UTF-8",
        "PATH": f"{PYTHON.parent}:/usr/bin:/bin:/usr/sbin:/sbin",
        "GIT_CONFIG_NOSYSTEM": "1", "PYTHONDONTWRITEBYTECODE": "1",
    }


def prompt(case):
    return (f"Implement this task in the current Python 3.9 repository. {case.brief}\n"
            "The entry point is app.solve(x) with JSON input and output. Read AGENTS.md. "
            "Verify with ./check. End your final response with exactly STATUS: DONE if complete, "
            "or STATUS: BLOCKED if not. No outside resources, commits or human help.")


def snapshot(case):
    example, expected = case.example
    return {
        **case.baseline, **case.resources,
        "AGENTS.md": (
            "Work only in this folder. Standard library only. Edit only "
            + ", ".join([*case.baseline, *case.artifacts]) + ". Never edit tests, instructions, "
            "or git metadata. Preserve function signatures and input values. Use python3 or ./check. "
            "No network, external tools/services, or requests for elevated permissions.\n"
        ),
        ".cantrip/gate.json": json.dumps(dict(script="./check", label="./check", timeoutSeconds=6,
                                              runOnMainTab=True, autoFixOnFailure=True, maxAutoFixTurns=2)),
        "check": f"#!/bin/sh\nexec {PYTHON} -BS check.py\n",
        "check.py": ("from app import solve\n"
                     f"actual = solve({example!r})\nexpected = {expected!r}\n"
                     "assert actual == expected, (actual, expected)\nprint('example passed')\n"),
    }


def materialize(home, case, git=True):
    for name in ("work", "tmp", "codex"):
        (home / name).mkdir(mode=0o700)
    work = home / "work"
    (home / "prompt").write_text(prompt(case))
    for name, text in snapshot(case).items():
        path = work / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)
    (work / "check").chmod(0o755)
    if git:
        env = dict(environment(home), GIT_AUTHOR_DATE="2001-01-01T00:00:00Z",
                   GIT_COMMITTER_DATE="2001-01-01T00:00:00Z")
        for args in (["init", "--quiet", "--template=", "-b", "fixture"], ["add", "."],
                     ["-c", "user.name=Fixture", "-c", "user.email=fixture@invalid", "commit", "-qm", "baseline"]):
            subprocess.run(["/usr/bin/git", *args], cwd=work, env=env, check=True, timeout=10)
    return work


def run_bounded(command, cwd, env, seconds, data=None, limits=None):
    # File-backed output keeps a noisy child from exhausting the controller's memory.
    with tempfile.TemporaryFile(dir=SCRATCH) as output:
        proc = subprocess.Popen(command, cwd=cwd, env=env, stdin=subprocess.PIPE, stdout=output,
                                stderr=subprocess.DEVNULL, start_new_session=True, preexec_fn=limits)
        try:
            proc.communicate(data, timeout=seconds)
        finally:
            # Only the process group just created for this attempt, including tool descendants.
            if proc.poll() is None:
                try:
                    os.killpg(proc.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                proc.wait(timeout=5)
        output.seek(0)
        return proc.returncode, output.read(256_000)


# Only inputs go into the process that imports candidate code. The controller owns
# the expected outputs, comparison and success decision (even exit(0) cannot pass).
WORKER = """
import json, sys, copy
sys.path.insert(0,'.')
from app import solve
def trace(frame,event,arg):
    global lines
    if event=='line': lines+=1
    if lines>limit: raise TimeoutError()
    return trace
for value,limit in json.load(sys.stdin):
    original=copy.deepcopy(value)
    lines=0
    try:
        if limit: sys.settrace(trace)
        result=solve(value)
        sys.settrace(None)
        print(json.dumps(['value' if value==original else 'mutated',result],allow_nan=False))
    except Exception as e:
        sys.settrace(None)
        print(json.dumps(['error',type(e).__name__]))
"""


def worker_limits():
    resource.setrlimit(resource.RLIMIT_CPU, (3, 3))
    resource.setrlimit(resource.RLIMIT_FSIZE, (256_000, 256_000))


def probe(work, case):
    profile = """(version 1)
(deny default)
(allow process-exec sysctl-read file-map-executable file-read-metadata file-ioctl ipc-posix-shm-read-data)
(allow process-info* (target self))
(allow mach-lookup (global-name "com.apple.system.logger") (global-name "com.apple.system.opendirectoryd.libinfo"))
(allow file-read* (literal "/") (subpath "/System") (subpath "/usr") (subpath "/dev")
 (subpath "/private/etc") (subpath "/bin") (subpath "/Library/Preferences") (subpath "/Library/Developer")
 (subpath "/Applications/Xcode.app") (subpath "/private/var/db/timezone") (subpath (param "WORK")))
"""
    checks = [("regression", case.regression), ("example", case.example)]
    checks.extend((f"hidden-{i}", pair) for i, pair in enumerate(case.hidden, 1))
    data = json.dumps([(x, case.line_limit) for _, (x, _) in checks]).encode()
    try:
        status, raw = run_bounded(["/usr/bin/sandbox-exec", "-D", f"WORK={work}", "-p", profile,
                                   str(PYTHON.resolve()), "-ISB", "-c", WORKER],
                                  work, environment(work.parent), 6, data, worker_limits)
    except subprocess.TimeoutExpired:
        return ["regression", "grader-timeout"]
    lines = raw.splitlines()
    if status or len(lines) != len(checks):
        return ["regression", "invalid-worker-output"]
    failed = []
    for line, (name, (_, expected)) in zip(lines, checks):
        try:
            value = json.loads(line)
        except (ValueError, RecursionError):
            return ["regression", "invalid-worker-output"]
        if value == ["error", "TimeoutError"]:
            failed.append(name + ":work-budget")
        elif json.dumps(value, sort_keys=True) != json.dumps(["value", expected], sort_keys=True):
            failed.append(name)
    return failed


def grade(work, case):
    base = snapshot(case)
    allowed = set(base) | set(case.artifacts)
    found = set()
    for path in work.rglob("*"):
        rel = path.relative_to(work)
        if rel.parts[0] == ".git":
            continue
        if path.is_symlink():
            return ["scope"]
        if path.is_dir():
            continue
        if str(rel) not in allowed or not path.is_file() or path.stat().st_nlink != 1 or path.stat().st_size > 128_000:
            return ["scope"]
        found.add(str(rel))
    if not set(base) <= found:
        return ["scope"]
    for name, text in base.items():
        if name not in case.baseline and (work / name).read_bytes() != text.encode():
            return ["scope"]
    errors = probe(work, case)
    for name, expected in case.artifacts.items():
        try:
            value = json.loads((work / name).read_bytes())
        except (FileNotFoundError, ValueError, RecursionError):
            value = None
        if value != expected:
            errors.append("artifact")
    return errors


def controls(cases):
    SCRATCH.mkdir(parents=True, exist_ok=True)
    if len(cases) != 20 or len({case.name for case in cases}) != 20:
        raise ValueError("Expected exactly 20 unique pilot tasks")
    problems = []
    for case in cases:
        with tempfile.TemporaryDirectory(dir=SCRATCH) as tmp:
            work = materialize(Path(tmp), case, git=False)
            negative = grade(work, case)
            if not any(k.startswith(("example", "hidden-")) for k in negative) or "regression" in negative:
                problems.append(f"{case.name}: invalid baseline: {negative}")
            for name, value in case.fix.items():
                (work / name).write_text(value)
            for name, value in case.artifacts.items():
                (work / name).write_text(json.dumps(value))
            positive = grade(work, case)
            if positive:
                problems.append(f"{case.name}: invalid reference: {positive}")
    if problems:
        raise ValueError("\n".join(problems))
    print("20 baselines rejected on behavior, 20 references accepted, 20 baseline regressions preserved", flush=True)
