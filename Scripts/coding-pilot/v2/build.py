"""Build test adapters from immutable source exports. No inference, live app or git checkout changes."""

import json
import os
import shutil
import subprocess
import tempfile
from pathlib import Path

from fixtures_v2 import BRIDGE, PINS, ROOT, SCRATCH, pilot


def source_id(arm):
    return subprocess.check_output(["git", "rev-parse", PINS[arm] + ":Sources"], cwd=ROOT, text=True).strip()


def bundle(arm):
    return SCRATCH / ("original" if arm == "native" else arm) / "DuplexVoiceTests.xctest"


def signature(arm):
    return dict(revision=PINS[arm], sources=source_id(arm), adapter=pilot.digest(BRIDGE.read_bytes()),
                binary=pilot.digest((bundle(arm) / "Contents/MacOS/DuplexVoiceTests").read_bytes()))


def check_binaries():
    pins = json.loads((SCRATCH / "pins.json").read_text())
    if pins != {k: signature(k) for k in PINS}:
        raise RuntimeError("Test bundle or benchmark bridge changed; check frozen source exports")
    return pins


def build():
    SCRATCH.mkdir(exist_ok=True, parents=True)
    if (SCRATCH / "results.json").exists():
        raise RuntimeError("Do not replace binaries during an experiment")
    pins = {}
    for arm, sha in PINS.items():
        if shutil.disk_usage(ROOT).free < 23_000_000_000:
            raise RuntimeError("Less than 3 GB build space above the 20 GB reserve")
        with tempfile.TemporaryDirectory(dir=SCRATCH) as d:
            dest = Path(d)
            archive = subprocess.check_output(["git", "archive", sha, "Package.swift", "Sources",
                                                "Tests/DuplexVoiceTests/CodingPilotXCTests.swift"], cwd=ROOT)
            subprocess.run(["tar", "-xf", "-"], input=archive, cwd=dest, check=True)
            shutil.copy2(BRIDGE, dest / BRIDGE.relative_to(ROOT))
            log = SCRATCH / f"{arm}-compile.log"
            with log.open("w") as out:
                subprocess.run(["swift", "test", "-j", "3", "--filter", "CodingPilotXCTests/testPilotContracts"],
                               cwd=dest, stdout=out, stderr=subprocess.STDOUT, check=True)
            if "Executed 1 test, with 0 failures" not in log.read_text():
                raise RuntimeError("Pilot contract did not execute")
            binary = bundle(arm)
            binary.parent.mkdir(exist_ok=True)
            shutil.copytree(dest / ".build/debug" / binary.name, binary, dirs_exist_ok=True)
            pins[arm] = signature(arm)
            print(arm, pins[arm], flush=True)
    pilot.save(SCRATCH / "pins.json", pins)


if __name__ == "__main__":
    os.umask(0o077)
    build()
