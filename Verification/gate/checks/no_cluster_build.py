"""The host compiles without the cluster's module, as the session tab suites build it."""

from __future__ import annotations

from ..model import Control, Result
from . import Run


def check(run: Run) -> Result:
    payload = run.no_cluster_build
    caught = bool(run.artifact("no_cluster_build", "control_caught"))
    return Result(
        "suite-host-compiles-without-cluster", "EXISTING SUITE", bool(payload and payload.get("passed")),
        (payload or {}).get("detail", "the sources were not compiled"),
        Control("ClusterBundles.swift as it was until 2026-12-30, naming the cluster's store outside #if canImport(CantripCluster)",
                caught, "value of type 'ClusterHost' has no member 'withKernel'" if caught else "compiled, or did not run"),
        suite="no-cluster-build")
