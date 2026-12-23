"""Reference for which tab a `cantrip` command belongs to (`CLIServer.resolveVerifiedCaller`).

Written from the rules, not from the Swift:
- A process that doesn't descend from the host is a terminal, whatever ID it carries.
- The host gives a tab's own process its tab ID, so the ID closest to the host is the real one; an ID
  further down was set by something the tab ran.
- A command the host runs for itself (a goal check, a gate, a hook) belongs to no tab. Any ID in a tree
  that has one is forged, so the caller stays unverified.
- A process under the host with no ID anywhere is unverified.

Rows are {"event", "result"} as HostCommandCallerXCTests records them. `event["ids"]` lists each
process's ID ("none", "A", "B") from the caller up to the host's direct child; `hostCommand` is the
position of the host's own command in that list, or -1.
"""

from __future__ import annotations

from typing import List


def expected(event: dict, know_host_commands: bool = True, closest_to_host: bool = True) -> str:
    """`know_host_commands=False` ignores the host's own commands, as the host did before.
    `closest_to_host=False` believes the ID nearest the caller."""
    if not event["underHost"]:
        return "terminal"
    if know_host_commands and event["hostCommand"] >= 0:
        return "unverified"
    ids = [i for i in event["ids"] if i != "none"]
    if not ids:
        return "unverified"
    return ids[-1] if closest_to_host else ids[0]


def mismatches(rows: List[dict], **variant) -> List[dict]:
    out = []
    for r in rows:
        want = expected(r["event"], **variant)
        if r["result"] != want:
            out.append({"event": r["event"], "implementation": r["result"], "reference": want})
    return out
