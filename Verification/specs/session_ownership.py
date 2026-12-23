"""Executable form of Specs/tla/SessionOwnership.tla (`TabMoves.takeOver`, `TabShips`, `OutsideActions`).

`broken=True` takes an append without looking at the session's epoch.
"""

from __future__ import annotations

RUNNERS = ("a", "b", "c")


def _set(values, index, value):
    return values[:index] + (value,) + values[index + 1:]


class SessionOwnership:
    name = "SessionOwnership"

    def __init__(self, max_epoch: int = 4, max_step: int = 3, broken: bool = False):
        self.max_epoch, self.max_step, self.broken = max_epoch, max_step, broken
        self.invariants = {
            "OneWriterPerEpoch": lambda s: len({h for h in s["has"] if h}) == sum(1 for h in s["has"] if h),
            "NoStaleAppend": lambda s: not s["stale"],
            "ActionAtMostOnce": lambda s: all(n <= 1 for n in s["acted"]),
            "ResumesFromShipped": lambda s: not s["behind"],
        }

    def init(self):
        n = self.max_step
        return dict(owner="a", epoch=1, has=(1, 0, 0), at=(0, 0, 0), shipped=0, log=0, intent=("none",) * n,
                    may=(0, 0, 0), acted=(0,) * n, stale=False, behind=False)

    def next(self, s):
        for i, r in enumerate(RUNNERS):
            has, at, may = s["has"][i], s["at"][i], s["may"][i]
            owns = has == s["epoch"] and s["owner"] == r
            # The step after the last finished one has index `at` here.
            if owns and at < self.max_step and s["intent"][at] == "none":
                yield f"Intend({r})", dict(s, intent=_set(s["intent"], at, "open"), may=_set(s["may"], i, at + 1))
            if has and may:
                yield f"Act({r})", dict(s, acted=_set(s["acted"], may - 1, min(2, s["acted"][may - 1] + 1)),
                                        at=_set(s["at"], i, may), may=_set(s["may"], i, 0))
            if owns and at and s["intent"][at - 1] == "open":
                yield f"Confirm({r})", dict(s, intent=_set(s["intent"], at - 1, "done"))
            if has and at and (owns or self.broken):
                yield f"Append({r})", dict(s, log=at, stale=s["stale"] or has < s["epoch"])
            if owns and at > s["shipped"]:
                yield f"Ship({r})", dict(s, shipped=at)
            if r != s["owner"] and s["epoch"] < self.max_epoch:
                yield f"Recover({r})", dict(
                    s, owner=r, epoch=s["epoch"] + 1, has=_set(s["has"], i, s["epoch"] + 1),
                    at=_set(s["at"], i, s["shipped"]), may=_set(s["may"], i, 0),
                    intent=tuple("unknown" if x == "open" else x for x in s["intent"]))
            if owns and at < self.max_step and not may and s["intent"][at] in ("done", "unknown"):
                yield f"SkipKnown({r})", dict(s, at=_set(s["at"], i, at + 1))
            if has and not owns:
                yield f"Refused({r})", dict(s, has=_set(s["has"], i, 0))
