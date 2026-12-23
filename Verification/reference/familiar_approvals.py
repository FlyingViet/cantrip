"""Reference for Familiar's suggestion cards (Approve, Edit, Dismiss) and the Scout's scope.

Written from the owner's rules, not from the Swift:
- Approve starts a suggestion's work; with an edit, the approved suggestion carries the user's
  version (trimmed) instead of the suggested prompt. Only `ask` and `createSpace` take a prompt, so
  an edit to any other kind is refused (400) and the card stays active. An edit that is empty
  after trimming, or longer than 6,000 characters, is refused the same way.
- A suggested request is what the approved work gets to see, so it is saved whole up to 6,000
  characters (the same as a handoff). A longer one is refused (422) and not saved; it is never cut.
- A card that was already approved or dismissed can't be approved again (409), so its work can't
  start twice.
- Finance and message cards are private whatever the Scout says, and a card without the flag is
  private (fail closed); other cards follow the flag.
- Dismiss removes the card and keeps its topic out of new proposals for a week (7 days).
- With no focus goals the Scout may suggest in any area of life or work, and the work starts only
  when the user approves.

Rows are {"event", "result"} as FamiliarApprovalXCTests records them.
"""

from __future__ import annotations

from typing import Dict, List

EDITABLE = ("ask", "createSpace")
MAX_EDIT = 6000
MAX_REQUEST = 6000


def expected(event: dict, honor_edits: bool = True, refuse_handled: bool = True,
             fail_closed: bool = True, keep_whole: bool = True) -> Dict:
    """`honor_edits=False` is the behaviour before Edit: the edited prompt was ignored and the
    suggested one ran, whatever the kind. `refuse_handled=False` is the behaviour before the
    status check: any card could be approved again. `fail_closed=False` is the behaviour before
    private-by-default: only the Scout's own flag made a card private. `keep_whole=False` is the
    behaviour before whole requests: a suggested request was cut at 1,200 characters."""
    kind = event["kind"]
    if kind == "request":
        length = event["length"]
        if not keep_whole:
            return {"outcome": "accepted", "length": min(length, 1200), "keepsEnding": length <= 1200}
        if length > MAX_REQUEST:
            return {"outcome": "refused", "status": 422, "saved": False}
        return {"outcome": "accepted", "length": length, "keepsEnding": True}
    if kind == "privacy":
        if not fail_closed:
            return {"private": bool(event["flag"])}
        return {"private": event["flag"] is not False or event["category"] in ("finance", "message")}
    if kind == "again":
        if refuse_handled:
            return {"outcome": "refused", "status": 409}
        return {"outcome": "accepted", "status": "accepted"}
    if kind == "dismiss":
        return {"listed": False, "suppressedWithinWeek": True, "suppressedAfterWeek": False}
    if kind == "scout":
        return {"openScope": True, "anyArea": True, "onlyAfterApproval": True, "supportsEditedApproval": True}
    original = event["original"]
    edit = event["edit"]
    if edit is None or not honor_edits:
        return {"outcome": "accepted", "status": "accepted", "prompt": original}
    trimmed = edit.strip() if not edit.startswith("<") else edit
    length = event["editLength"]
    if kind not in EDITABLE or not trimmed or length > MAX_EDIT:
        return {"outcome": "refused", "status": 400, "stillActive": True}
    return {"outcome": "accepted", "status": "accepted", "prompt": trimmed}


def mismatches(rows: List[dict], **variant) -> List[dict]:
    out = []
    for r in rows:
        want = expected(r["event"], **variant)
        if r["result"] != want:
            out.append({"event": r["event"], "implementation": r["result"], "reference": want})
    return out
