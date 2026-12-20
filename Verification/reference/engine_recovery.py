"""Reference for what Cantrip does after a headless host exits unexpectedly.

Written from the rule, not from the Swift: the supervisor (launchd) gets `confirm_within`
seconds to bring a host back; after that each repair the host has is tried in order, each
getting `repair_settles` seconds to show a running host; then the failure is reported.
"""

from __future__ import annotations

from typing import Callable, List, Optional

CONFIRM_WITHIN = 30
REPAIR_SETTLES = 20


def next_action(host_running: bool, elapsed: float, repairs_tried: int, since_last_repair: float,
                repairs: List[str], confirm_within: float = CONFIRM_WITHIN,
                repair_settles: float = REPAIR_SETTLES) -> str:
    if host_running:
        return "done"
    if repairs_tried == 0:
        if elapsed < confirm_within:
            return "wait"
    elif since_last_repair < repair_settles:
        return "wait"
    remaining = repairs[repairs_tried:]
    return remaining[0] if remaining else "giveUp"


def next_action_before_fix(host_running: bool, elapsed: float, repairs_tried: int, since_last_repair: float,
                           repairs: List[str], **_) -> str:
    """The watcher before the fix: it trusted the supervisor ("its supervisor restarts it")."""
    return "done" if host_running else "wait"


def simulate(rule: Callable[..., str], scenario: dict, repairs: List[str], horizon: int) -> dict:
    """Second by second: launchd as the scenario describes it, and `rule` deciding what to do.

    Returns when a host runs again (None if it never does within `horizon` seconds) and the
    repairs made.
    """
    stale = bool(scenario["spawn_fails_until_registered_again"])
    up_at: Optional[int] = None if stale else int(scenario.get("respawn_after_s", 10))
    made: List[str] = []
    last_repair = 0
    for second in range(horizon + 1):
        running = up_at is not None and second >= up_at
        action = rule(running, second, len(made), second - last_repair, repairs)
        if action == "done":
            return {"running_after_s": second, "repairs": made}
        if action == "giveUp":
            break
        if action in ("reregister", "launchDirectly"):
            made.append(action)
            last_repair = second
            if action == "reregister":
                up_at = second + int(scenario["engine_up_after_registering_s"])
            else:
                up_at = second + 2
    return {"running_after_s": None, "repairs": made}
