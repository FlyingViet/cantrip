"""The daily cleanup of the user's temporary folder."""

from __future__ import annotations

from ..model import Control, Result
from . import Run

SWIFT_CLASSES = ("TemporaryFolderSweepXCTests",)


def check(run: Run) -> Result:
    result = run.suite("suite-temporary-folder-sweep", list(SWIFT_CLASSES),
                       "the daily cleanup removes only tmp.* and cantrip-verify-home-* folders of the user's temporary "
                       "folder that are idle for a day and not open")
    seen = run.artifact("swift", "temporary_folder_sweep.json")
    blind = run.artifact("swift", "temporary_folder_sweep_blind.json")
    result.passed = result.passed and seen == {"kept": 2, "open": 2}
    caught = blind == {"kept": 0, "open": 1}
    result.control = Control("a cleanup that isn't told which files are open", caught,
                             "it removes the open folder" if caught else f"recorded {blind}")
    return result
