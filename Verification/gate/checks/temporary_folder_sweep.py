"""The daily cleanup of the user's temporary folder."""

from __future__ import annotations

from ..model import Control, Result
from . import Run

SWIFT_CLASSES = ("TemporaryFolderSweepXCTests",)


def check(run: Run) -> Result:
    result = run.suite("suite-temporary-folder-sweep", list(SWIFT_CLASSES),
                       "the daily cleanup removes only tmp.* and cantrip-verify-home-* folders of the user's temporary "
                       "folder that are idle for a day and not open")
    lines = run.artifact("swift", "temporary_folder_sweep", [])
    blind = "temporary folder sweep, not told what is open: 0 of 1 open folders kept"
    result.passed = result.passed and "temporary folder sweep: 2 of 2 open folders kept" in lines
    result.control = Control("a cleanup that isn't told which files are open", blind in lines,
                             "it removes the open folder" if blind in lines else "did not run")
    return result
