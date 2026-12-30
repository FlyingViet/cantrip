"""No test leaves a tool server list in the home that every test of a run shares."""

from __future__ import annotations

from ..model import Control, Result
from . import Run

SWIFT_CLASSES = ("MCPSharedProcessXCTests", "FamiliarAtmosphereXCTests")


def check(run: Run) -> Result:
    result = run.suite("suite-tool-server-list-guard", list(SWIFT_CLASSES),
                       "each test keeps its tool server list in a file of its own, and one that leaves a list in the shared home fails by name")
    caught = "tool server list guard: a list left in the shared home is refused and removed" in run.artifact("swift", "tool_server_list_guard", [])
    result.control = Control("a test that saves its list to the shared home, as the Familiar connection test did until 2026-12-30",
                             caught, "it fails, by name" if caught else "accepted, or did not run")
    return result
