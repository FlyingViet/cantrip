"""Temporary homes of tests are removed on every way out."""

from __future__ import annotations

from ..model import Control, Result
from . import Run


def check(run: Run) -> Result:
    lines = run.artifact("host_fast", "temp_home", [])
    now = next((line for line in lines if line.startswith("with-temp-home: ")), "")
    before = next((line for line in lines if line.startswith("mktemp and a trap: ")), "")
    return Result(
        "suite-temp-homes-removed", "EXISTING SUITE", now.count(" removed") == 7 and "LEFT" not in now,
        now or "make test-temp-home did not run",
        Control("the Makefile's recipe until 2026-12-28, mktemp -d and an EXIT trap",
                "only make terminated LEFT" in before and "killed LEFT" in before, before or "did not run"),
        suite="host-fast")
