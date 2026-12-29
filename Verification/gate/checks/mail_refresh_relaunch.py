"""mail-refresh relaunches a frozen Apple Mail, once."""

from __future__ import annotations

from ..model import Control, Result
from . import Run


def check(run: Run) -> Result:
    payload = run.mail_refresh
    accepted = ((payload or {}).get("artifacts") or {}).get("accepted_breaks")
    return Result(
        "suite-mail-refresh-relaunch", "EXISTING SUITE", bool(payload and payload.get("passed")),
        (payload or {}).get("detail", "the mail-refresh tests did not run"),
        Control("mail-refresh that only reports a frozen Mail, relaunches without a stale index, has no hourly limit, "
                "or takes a missing permission for a freeze", accepted == [],
                "each fails its test" if accepted == [] else "accepted: " + ", ".join(accepted or ["did not run"])),
        suite="mail-refresh")
