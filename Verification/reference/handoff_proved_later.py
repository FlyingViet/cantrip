"""Reference for a Home handoff's later proofs (`provedLater`).

Written from the owner's rules (2026-12-20 audit: 15 of 20 checked handoffs read "not met" because
their finish line asked for proof that could only exist later), not from the Swift:
- The check at the end of a turn grades only `doneWhen`. Later proofs are listed for the tab and
  named to the checker as not part of it; they are never in its criteria.
- How a handoff stands, for the counts:
    - the done-now check missed, with nothing it waits for: failed;
    - the done-now check couldn't decide: unchecked;
    - the done-now check waits on an install, a scheduled run or the user: waiting (on that);
    - the done-now check passed, or there was none: failed if a later proof was seen failing, else
      waiting (on the first open later proof's kind) while one is open, else met. A handoff with
      neither a check nor later proofs has no standing.
- The state reported for it: the done-now check's own label until that check has passed
  (`notMet`, `unchecked`, `waitingInstall` ...); after that `laterFailed`, `waiting<Kind>` of the
  first open later proof, or `met`.
- First-try acceptance is about the done-now check alone: it counts handoffs whose done-now check
  gave a real verdict (met, or missed without a wait) and, of those, the ones met on the first try.
- One later check turns its item to met only on a confident (>= 0.6) met verdict with a quote and
  nothing outstanding; to failed only on a confident observed failure with its quote; anything else
  (missing proof, still waiting, unsure, the check not running) leaves it waiting. A later proof is
  never sent back to the tab.

Rows are {"event", "result"} as HandoffProvedLaterXCTests records them.
"""

from __future__ import annotations

from typing import Dict, List, Optional

SEND_BACK_CONFIDENCE = 0.6


def _label(done_now: Optional[str], waiting: Optional[str]) -> Optional[str]:
    if done_now is None:
        return None
    if done_now == "notMet" and waiting:
        return "waiting" + waiting[0].upper() + waiting[1:]
    return done_now


def standing(event: dict, split: bool = True) -> Dict:
    """`split=False` is the behaviour before the split: a later proof was one more Done when
    criterion, so a handoff with one still open read as not met and counted as a failed check."""
    done_now, waiting, later, first_try = event["doneNow"], event["waiting"], event["later"], event["firstTry"]
    open_kinds = [item["kind"] for item in later if item["state"] == "waiting"]
    failed = any(item["state"] == "failed" for item in later)
    passed = done_now in ("met", None)
    if not split and passed and (open_kinds or failed):
        return {"standing": "failed", "waitingFor": None, "label": "notMet", "graded": 1, "passed": 0}
    if done_now == "notMet" and not waiting:
        result, waits_for = "failed", None
    elif done_now == "unchecked":
        result, waits_for = "unchecked", None
    elif done_now == "notMet":
        result, waits_for = "waiting", waiting
    elif failed:
        result, waits_for = "failed", None
    elif open_kinds:
        result, waits_for = "waiting", open_kinds[0]
    else:
        result, waits_for = ("met" if (done_now == "met" or later) else None), None
    if passed and later:
        label = "laterFailed" if failed else ("waiting" + open_kinds[0][0].upper() + open_kinds[0][1:] if open_kinds else "met")
    else:
        label = _label(done_now, waiting)
    graded = done_now == "met" or (done_now == "notMet" and not waiting)
    return {"standing": result, "waitingFor": waits_for, "label": label, "graded": 1 if graded else 0,
            "passed": 1 if done_now == "met" and first_try else 0}


def later_check(event: dict, missing_is_failure: bool = False) -> Dict:
    """`missing_is_failure=True` grades a later proof like a done-now criterion: proof that isn't
    there yet is a miss."""
    if not event["ran"]:
        return {"state": "waiting"}
    sure = event["confidence"] >= SEND_BACK_CONFIDENCE
    if event["met"]:
        clean = event["issue"] is None and event["waitingFor"] is None
        return {"state": "met" if clean and sure and event["quoted"] else "waiting"}
    if event["waitingFor"] is not None or not sure:
        return {"state": "waiting"}
    if event["issue"] == "failedCheck":
        return {"state": "failed" if event["quoted"] else "waiting"}
    return {"state": "failed" if missing_is_failure else "waiting"}


def turn_end(event: dict, later_in_criteria: bool = False) -> Dict:
    """`later_in_criteria=True` is a brief that puts the later proofs on the finish line."""
    later = event["later"]
    criteria = event["doneWhen"]
    if later_in_criteria and later:
        criteria = criteria + "\n" + "\n".join(later)
    return {"criteria": criteria, "named": [] if later_in_criteria else later, "listedForTab": len(later)}


def expected(event: dict, **variant) -> Dict:
    kind = event["kind"]
    if kind == "standing":
        return standing(event, **{k: v for k, v in variant.items() if k == "split"})
    if kind == "laterCheck":
        return later_check(event, **{k: v for k, v in variant.items() if k == "missing_is_failure"})
    return turn_end(event, **{k: v for k, v in variant.items() if k == "later_in_criteria"})


def mismatches(rows: List[dict], **variant) -> List[dict]:
    out = []
    for r in rows:
        want = expected(r["event"], **variant)
        if r["result"] != want:
            out.append({"event": r["event"], "implementation": r["result"], "reference": want})
    return out
