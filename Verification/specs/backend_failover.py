"""Executable form of Specs/tla/BackendFailoverLifecycle.tla.

`broken=True` reproduces the negative-control model (a silent 0-token turn is recorded as a
successful reply) so the checker can be shown to reject it.
"""

from __future__ import annotations

ERRORS = ("usage_limit", "individual_quota", "outage", "unrecognised", "explicit_non_failover")
HARD = {"refused_limited", "outage"}
SOFT_OR_HARD = {"predicted_limited", "refused_limited", "outage"}


class BackendFailoverLifecycle:
    name = "BackendFailoverLifecycle"

    def __init__(self, num_backends: int = 3, broken: bool = False):
        self.n = num_backends
        self.broken = broken
        self.invariants = {
            "NoSilentEmptySuccess": lambda s: s["turnState"] != "completed" or s["hasOutput"],
            "ExplicitNonFailoverStaysPut": lambda s: s["turnState"] != "failed_non_failover"
            or s["lastFailure"] == "explicit_non_failover",
            "FailClosedNeverHaltsWithUsableBackup": lambda s: s["turnState"] != "exhausted"
            or all(h in HARD for h in s["backendHealth"]),
            "PredictedLimitNeverBlocksLastResort": lambda s: s["turnState"] != "exhausted"
            or "predicted_limited" not in s["backendHealth"],
            "BoundedAttemptsNoLoops": lambda s: len(s["attempted"]) <= self.n
            and (s["turnState"] != "running" or s["activeBackend"] in s["attempted"]),
        }

    def init(self):
        return {
            "turnState": "idle", "activeBackend": 0, "hasOutput": False,
            "backendHealth": tuple("healthy" for _ in range(self.n)),
            "attempted": frozenset(), "lastFailure": "none", "fallbackCount": 0,
        }

    # Pre-send routing: stay on the primary unless it is blocked and a usable backup exists.
    def start_pick(self, health):
        if health[0] not in SOFT_OR_HARD:
            return 1
        usable = [b for b in range(2, self.n + 1) if health[b - 1] not in SOFT_OR_HARD]
        return usable[0] if usable else 1

    # After a failure: first usable backup not yet tried; as a last resort one that only a
    # usage read blocks; 0 when nothing is left.
    def select_candidate(self, health, excluded):
        healthy = [b for b in range(1, self.n + 1) if b not in excluded and health[b - 1] not in SOFT_OR_HARD]
        if healthy:
            return healthy[0]
        last = [b for b in range(1, self.n + 1) if b not in excluded and health[b - 1] not in HARD]
        return last[0] if last else 0

    def _fail_over(self, s, health, reason):
        pick = self.select_candidate(health, s["attempted"])
        if pick:
            return dict(s, turnState="running", activeBackend=pick, hasOutput=False, backendHealth=health,
                        attempted=s["attempted"] | {pick}, lastFailure=reason,
                        fallbackCount=s["fallbackCount"] + 1)
        return dict(s, turnState="exhausted", activeBackend=0, backendHealth=health, lastFailure=reason)

    def next(self, s):
        health = s["backendHealth"]
        if s["turnState"] == "idle":
            for b in range(1, self.n + 1):
                if health[b - 1] == "healthy":
                    yield f"MarkPredictedLimit({b})", dict(s, backendHealth=_set(health, b, "predicted_limited"))
                if health[b - 1] != "healthy":
                    yield f"ExpireCooldown({b})", dict(s, backendHealth=_set(health, b, "healthy"))
            pick = self.start_pick(health)
            yield "StartTurn", dict(s, turnState="running", activeBackend=pick, hasOutput=False,
                                    attempted=frozenset({pick}), lastFailure="none",
                                    fallbackCount=1 if pick > 1 else 0)
        if s["turnState"] == "running":
            active = s["activeBackend"]
            if not s["hasOutput"]:
                yield "EmitOutput", dict(s, hasOutput=True)
            if s["hasOutput"] or self.broken:
                yield "BackendFinishes", dict(s, turnState="completed", activeBackend=0, lastFailure="none")
            else:
                yield "BackendFinishes", self._fail_over(s, _set(health, active, "outage"), "silent_empty")
            for err in ERRORS:
                if err == "explicit_non_failover":
                    nxt = dict(s, turnState="failed_non_failover", activeBackend=0, lastFailure=err)
                elif err in ("usage_limit", "individual_quota"):
                    # A limit and an outage can both be active; health reports the outage.
                    kept = "outage" if health[active - 1] == "outage" else "refused_limited"
                    nxt = self._fail_over(s, _set(health, active, kept), err)
                else:
                    nxt = self._fail_over(s, _set(health, active, "outage"), err)
                yield f"BackendErrors({err})", nxt
        if s["turnState"] in ("completed", "failed_non_failover", "exhausted"):
            yield "ResetToIdle", dict(s, turnState="idle", activeBackend=0, hasOutput=False,
                                      attempted=frozenset(), lastFailure="none", fallbackCount=0)


def _set(health, backend, value):
    out = list(health)
    out[backend - 1] = value
    return tuple(out)
