"""Executable form of Specs/tla/CoordinatorLease.tla (`KernelStore`, `CoordinatorLease`, `CoordinatorSeat`, `StoreCommitter`).

`broken=True` takes the next epoch without comparing the row that was last seen.
"""

from __future__ import annotations


NO_ROW = (0, "none", 0)


def _set(values, index, value):
    return values[:index] + (value,) + values[index + 1:]


class CoordinatorLease:
    name = "CoordinatorLease"

    def __init__(self, devices=("a", "b", "c"), jobs=("j",), max_epoch: int = 3, max_renew: int = 0, broken: bool = False):
        self.devices, self.jobs = tuple(devices), tuple(jobs)
        self.max_epoch, self.max_renew, self.broken = max_epoch, max_renew, broken
        self.invariants = {
            "OneCoordinatorPerEpoch": lambda s: len({e for e in s["mine"] if e}) == sum(1 for e in s["mine"] if e),
            "NoStaleWriteApplied": lambda s: not s["stale"],
            "NoJobDispatchedTwice": lambda s: all(n <= 1 for n in s["ran"]),
        }

    def init(self):
        n, row = len(self.devices), NO_ROW
        return dict(row=row, seen=(row,) * n, ripe=(False,) * n, yes=(0,) * n, mine=(0,) * n,
                    job=(0,) * len(self.jobs), wire=frozenset(), ran=(0,) * len(self.jobs), highest=0, stale=False)

    def next(self, s):
        row = s["row"]
        epoch, holder, renew = row
        for i, d in enumerate(self.devices):
            seen, ripe, yes, mine = s["seen"][i], s["ripe"][i], s["yes"][i], s["mine"][i]
            if not mine and seen != row:
                yield f"Look({d})", dict(s, seen=_set(s["seen"], i, row), ripe=_set(s["ripe"], i, False))
            if not mine and not ripe:
                yield f"Ripen({d})", dict(s, ripe=_set(s["ripe"], i, True))
            if not mine and ripe and seen[0] < self.max_epoch and (row == seen or self.broken):
                taken = (seen[0] + 1, d, 0)
                yield f"TakeOver({d})", dict(s, row=taken, yes=_set(s["yes"], i, taken[0]))
            if epoch and holder == d:
                yield f"Renew({d})", dict(s, row=(epoch, d, (renew + 1) % (self.max_renew + 1)), yes=_set(s["yes"], i, epoch))
            if yes:
                yield f"Hold({d})", dict(s, mine=_set(s["mine"], i, yes), yes=_set(s["yes"], i, 0),
                                         seen=_set(s["seen"], i, NO_ROW), ripe=_set(s["ripe"], i, False))
            if mine:
                yield f"StepDown({d})", dict(s, mine=_set(s["mine"], i, 0))
            if epoch and holder == d:
                for n, j in enumerate(self.jobs):
                    if not s["job"][n]:
                        yield f"Dispatch({d},{j})", dict(s, job=_set(s["job"], n, epoch), wire=s["wire"] | {(j, epoch)})
        for m in s["wire"]:
            j, e = m
            n, rest = self.jobs.index(j), s["wire"] - {m}
            if e >= s["highest"] and s["ran"][n] < 2:
                yield f"Deliver({j},{e})", dict(s, wire=rest, highest=e, ran=_set(s["ran"], n, s["ran"][n] + 1))
            else:
                yield f"Deliver({j},{e})", dict(s, wire=rest)
            yield f"Lose({j},{e})", dict(s, wire=rest)
