"""Obligations with code of their own, one module each: a new one is a new file here, listed nowhere.

A module defines `check(run)`, which returns a Result or a list of them, and `SWIFT_CLASSES` when it
reads XCTest classes of the host suite. Shared helpers don't belong here.
"""

from __future__ import annotations

import importlib
import pkgutil
from dataclasses import dataclass
from pathlib import Path
from typing import List, Optional

from ..model import Result


@dataclass
class Run:
    """What the gate's suites left behind for this run; None for one that didn't run."""
    root: Path
    swift: Optional[dict] = None
    make_check: Optional[dict] = None
    host_fast: Optional[dict] = None
    witness: Optional[dict] = None
    mail_refresh: Optional[dict] = None
    no_cluster_build: Optional[dict] = None

    def artifact(self, suite: str, name: str, default=None):
        return ((getattr(self, suite) or {}).get("artifacts") or {}).get(name) or default

    def suite(self, oid: str, names: List[str], what: str) -> Result:
        """XCTest classes of the host suite: each ran and none of its tests failed."""
        classes = self.artifact("swift", "classes", {})
        ran = {n: classes.get(n) for n in names}
        passed = bool(ran) and all(c and c["failed"] == 0 and c["passed"] > 0 for c in ran.values())
        count = sum(c["passed"] for c in ran.values() if c)
        return Result(oid, "EXISTING SUITE", passed,
                      f"{what}: {count} tests passed ({', '.join(names)})" if passed
                      else f"{what}: " + ", ".join(f"{n} {c or 'did not run'}" for n, c in ran.items()),
                      suite="swift-host")


def modules() -> list:
    return [importlib.import_module(f"{__name__}.{m.name}") for m in sorted(pkgutil.iter_modules(__path__), key=lambda m: m.name)]


def swift_classes() -> List[str]:
    return [name for module in modules() for name in getattr(module, "SWIFT_CLASSES", ())]


def run_all(run: Run) -> List[Result]:
    results: List[Result] = []
    for module in modules():
        found = module.check(run)
        results += found if isinstance(found, list) else [found]
    return results
