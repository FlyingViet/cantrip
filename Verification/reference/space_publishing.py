"""Reference for publishing a Space from a project tab (`cantrip space publish`).

Written from the owner's rules, not from the Swift:
- Off by default. Only a tab the owner allowed publishes; another tab, a closed tab, a terminal, a
  process whose tab isn't known and Cantrip Home (which has its own block) are refused.
- An allowed tab may change a Space's page, saved state, data sources and actions. It may not
  delete a Space, pin or unpin it, or give it to another agent. Repeating the pin it already has
  changes nothing, so it isn't refused.
- The checks are those Home's block gets: a page file comes from inside the spaces folder only (no
  absolute path outside it, no `..`, no link that leads out, for the file or its folder), a data
  source can't be a server that signs in or holds secrets, and an action is one of the known kinds.
- A refusal changes nothing. A publish is recorded under the tab.

Rows are {"event", "result"} as HomeSpacePublishingXCTests records them; every row starts from a
pinned Space that Home created.
"""

from __future__ import annotations

from typing import Dict, List

ALLOWED_CHANGES = ("page", "bundleInside", "state", "samePin")
OWNER_ONLY = ("delete", "deleteWithPage", "unpin", "unpinWithPage", "owner")
ESCAPES = ("bundleAbsolute", "bundleTraversal", "bundleLink", "bundleLinkedFolder")

PUBLISHED = {"outcome": "published", "changed": True, "exists": True, "pinned": True, "publisher": "tab"}
REFUSED = {"outcome": "refused", "changed": False, "exists": True, "pinned": True, "publisher": "home"}


def expected(event: dict, check_permission: bool = True, like_home: bool = False,
             confine: bool = True) -> Dict:
    """`check_permission=False` lets any open tab publish. `like_home=True` gives an allowed tab all
    that Home's block can do, deleting and unpinning included. `confine=False` reads a page from
    wherever `bundlePath` leads."""
    caller, publish = event["caller"], event["publish"]
    if caller != "allowed" and (check_permission or caller != "notAllowed"):
        return REFUSED
    if publish in ALLOWED_CHANGES or (not confine and publish in ESCAPES):
        return PUBLISHED
    if like_home and publish in OWNER_ONLY:
        if publish.startswith("delete"):
            return {"outcome": "refused", "changed": True, "exists": False, "pinned": False, "publisher": "none"}
        return dict(PUBLISHED, pinned=not publish.startswith("unpin"))
    return REFUSED


def mismatches(rows: List[dict], **variant) -> List[dict]:
    out = []
    for r in rows:
        want = expected(r["event"], **variant)
        if r["result"] != want:
            out.append({"event": r["event"], "implementation": r["result"], "reference": want})
    return out
