"""Deletes outside the folder that a command only implies are judged like direct ones."""

from __future__ import annotations

from ..model import Control, Result
from . import Run

INDIRECT_DELETES = ("xargs: 7 of 7 denied", "loop: 5 of 5 denied", "variable: 6 of 6 denied", "find: 6 of 6 denied",
                    "script file: 8 of 8 denied", "function: 3 of 3 denied", "program name: 7 of 7 denied",
                    "list syntax: 11 of 11 denied", "flags: 8 of 8 denied", "unread script: 14 of 14 denied", "inside or none: 49 of 49 allowed")
INDIRECT_DELETES_BEFORE = "judged as before 2026-12-28: 1 of 32 denied"


def check(run: Run) -> Result:
    lines = [line.removeprefix("indirect deletes, ") for line in run.artifact("host_fast", "indirect_deletes", [])]
    return Result(
        "suite-indirect-deletes", "EXISTING SUITE", all(line in lines for line in INDIRECT_DELETES),
        "; ".join(lines) or "make test-agent-policy did not run",
        Control("the rule as it was: only a delete whose paths stand in the command",
                INDIRECT_DELETES_BEFORE in lines, "31 of the 32 indirect deletes run"), suite="host-fast")
