"""Reference for a join request that reaches a Mac host.

Written from the rule in docs/distributed-control-plane.md (one device is in one cluster, and only its
coordinator takes joins), not from the Swift:
- a device in no cluster founds one, which this request then waits in;
- a coordinator takes the request into the cluster it has and founds nothing;
- a member of another device's cluster refuses, names that coordinator, and founds nothing.

Rows are {"event", "result"} as ClusterHostXCTests records them.
"""

from __future__ import annotations

from typing import Dict, List


def expected(event: dict, member_founds: bool = False) -> Dict:
    """`member_founds=True` is the host before the fix: it only looked for a cluster file of its own."""
    standing = event["standing"]
    if standing == "member" and not member_founds:
        return {"status": 409, "namesCoordinator": True, "founded": False, "hasCluster": False}
    return {"status": 202, "namesCoordinator": False, "founded": standing != "coordinator", "hasCluster": True}


def mismatches(rows: List[dict], **variant) -> List[dict]:
    out = []
    for r in rows:
        want = expected(r["event"], **variant)
        if r["result"] != want:
            out.append({"event": r["event"], "implementation": r["result"], "reference": want})
    return out
