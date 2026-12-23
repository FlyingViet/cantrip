"""Executable form of Specs/tla/SessionMove.tla (`TabMoves.move` and `TabMoves.reconcile`).

`broken=True` takes a lost answer after the compare-and-set for a failure and lets the source go on.
"""

from __future__ import annotations

DEVICES = ("a", "b")


def _other(d):
    return "b" if d == "a" else "a"


def _go_on(turn, d):
    return _put(turn, d, "running" if dict(turn)[d] == "parked" else dict(turn)[d])


def _put(pairs, key, value):
    return tuple((k, value if k == key else v) for k, v in pairs)


class SessionMove:
    name = "SessionMove"

    def __init__(self, max_epoch: int = 7, broken: bool = False):
        self.max_epoch, self.broken = max_epoch, broken
        self.invariants = {
            "OnlyTheOwnerWorks": lambda s: all(
                s["owner"] == d for d in DEVICES if dict(s["runs"])[d] and not dict(s["held"])[d]),
            "NeverLost": lambda s: dict(s["runs"])[s["owner"]] or dict(s["staged"])[s["owner"]] == s["epoch"],
            "OwnerIsNotLeftHeld": lambda s: s["phase"] != "idle" or not (
                dict(s["runs"])[s["owner"]] and dict(s["held"])[s["owner"]]),
            "TurnRunsOnce": lambda s: all(s["owner"] == d and s["open"] for d in DEVICES if dict(s["turn"])[d] == "running"),
            "TurnKept": lambda s: not s["open"] or dict(s["turn"])[s["owner"]] != "none" or (
                dict(s["staged"])[s["owner"]] == s["epoch"] and dict(s["carries"])[s["owner"]]),
            "NotLeftParked": lambda s: s["phase"] != "idle" or dict(s["turn"])[s["owner"]] != "parked",
        }

    def init(self):
        return dict(owner="a", epoch=1, phase="idle", runs=(("a", True), ("b", False)),
                    held=(("a", False), ("b", False)), staged=(("a", 0), ("b", 0)),
                    turn=(("a", "none"), ("b", "none")), carries=(("a", False), ("b", False)), open=False)

    @staticmethod
    def _open(s, d):
        return dict(s, runs=_put(s["runs"], d, True), held=_put(s["held"], d, False), staged=_put(s["staged"], d, 0),
                    turn=_put(s["turn"], d, "running" if dict(s["carries"])[d] else "none"))

    @staticmethod
    def _close(s, d):
        return dict(s, runs=_put(s["runs"], d, False), held=_put(s["held"], d, False), turn=_put(s["turn"], d, "none"))

    def next(self, s):
        owner, epoch, phase, away = s["owner"], s["epoch"], s["phase"], _other(s["owner"])
        runs, staged = dict(s["runs"]), dict(s["staged"])
        turn, held = dict(s["turn"]), dict(s["held"])
        for d in DEVICES:
            if runs[d] and not held[d] and turn[d] == "none":
                yield f"Begin({d})", dict(s, turn=_put(s["turn"], d, "running"), open=True)
            if turn[d] == "running":
                yield f"End({d})", dict(s, turn=_put(s["turn"], d, "none"), open=False)
        if phase == "idle":
            if runs[owner] and epoch + 2 <= self.max_epoch:
                yield "Export", dict(s, held=_put(s["held"], owner, True), phase="exported",
                                     turn=_put(s["turn"], owner, "parked" if turn[owner] == "running" else turn[owner]))
            for d in DEVICES:
                if staged[d]:
                    yield f"Reconcile({d})", (self._open(s, d) if owner == d and staged[d] == epoch
                                              else dict(s, staged=_put(s["staged"], d, 0)))
                if runs[d] and owner != d:
                    yield f"Reconcile({d})", self._close(s, d)
        if phase == "exported":
            yield "Stage", dict(self._close(s, away), staged=_put(s["staged"], away, epoch + 1), phase="staged",
                                carries=_put(s["carries"], away, turn[owner] == "parked"))
        if phase in ("exported", "staged"):
            undone = dict(s, held=_put(s["held"], owner, False), phase="idle", turn=_go_on(s["turn"], owner))
            yield "Undo", dict(undone, staged=_put(s["staged"], away, 0))
            yield "Undo", undone
        if phase == "staged":
            yield "Place", dict(s, owner=away, epoch=epoch + 1, phase="placed")
        if phase == "placed":
            yield "Activate", dict(self._open(s, owner), phase="opened")
            yield "ActivateUnheard", dict(s, phase="opened")
            back = dict(s, owner=away, epoch=epoch + 1, held=_put(s["held"], away, False), phase="idle", turn=_go_on(s["turn"], away))
            yield "ActivateRefused", dict(back, staged=_put(s["staged"], owner, 0))
            yield "ActivateRefused", back
        if phase == "opened":
            yield "Retire", dict(self._close(s, away), phase="idle")
            yield "RetireUnheard", dict(s, phase="idle")
        if self.broken and phase in ("placed", "opened"):
            yield "GiveUp", dict(s, held=_put(s["held"], away, False), phase="idle", turn=_go_on(s["turn"], away))
