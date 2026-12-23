"""Executable form of Specs/tla/SteeringNoteDelivery.tla (notes sent into a running turn).

`broken=True` replaces the context without the notes that came after the checkpoint request, as
Cantrip did before the fix.
"""

from __future__ import annotations

REACHED = ("read", "carried", "delivered")


def _with(items, n):
    return tuple(sorted(set(items) | {n}))


def _without(items, gone):
    return tuple(i for i in items if i not in gone)


class SteeringNoteDelivery:
    name = "SteeringNoteDelivery"

    def __init__(self, notes=("n1", "n2"), broken: bool = False):
        self.notes, self.broken = tuple(notes), broken
        self.invariants = {
            "NoNoteLost": lambda s: all(v in ("none", "queued") or n in s["known"] or n in s["waiting"]
                                        for n, v in s["status"]),
            "ReceiptsAreTrue": lambda s: all(v not in REACHED or n in s["known"] for n, v in s["status"]),
        }

    def init(self):
        return dict(phase="working", status=tuple((n, "none") for n in self.notes), waiting=(), known=(), late=())

    def _set(self, s, n, value):
        return tuple((k, value if k == n else v) for k, v in s["status"])

    def next(self, s):
        status, phase = dict(s["status"]), s["phase"]
        for n in self.notes:
            if phase != "idle" and status[n] == "none":
                yield f"Steer({n})", dict(s, status=self._set(s, n, "sent"), waiting=_with(s["waiting"], n),
                                          late=_with(s["late"], n) if phase == "asked" else s["late"])
            if phase != "idle" and n in s["waiting"]:
                yield f"AgentReads({n})", dict(s, waiting=_without(s["waiting"], (n,)), known=_with(s["known"], n))
            if phase != "idle" and status[n] == "sent" and n in s["known"]:
                yield f"Receipt({n})", dict(s, status=self._set(s, n, "read"))
            if phase == "idle" and status[n] == "queued":
                yield f"DeliverQueued({n})", dict(s, phase="working", status=self._set(s, n, "delivered"),
                                                  known=_with(s["known"], n))
        if phase == "working":
            yield "AskCheckpoint", dict(s, phase="asked", late=())
        if phase == "asked" and self.broken:
            yield "SwitchContext", dict(s, phase="working", waiting=(), known=_without(s["known"], s["late"]), late=())
        if phase == "asked" and not self.broken:
            yield "SwitchContext", dict(
                s, phase="working", waiting=(), late=(),
                status=tuple((n, "carried" if v == "sent" or (n in s["late"] and v == "read") else v) for n, v in s["status"]),
                known=tuple(n for n in self.notes if status[n] not in ("none", "queued")))
        if phase != "idle":
            yield "TurnEnds", dict(s, phase="idle", waiting=(), late=(),
                                   status=tuple((n, "queued" if v == "sent" else v) for n, v in s["status"]))
        if phase == "idle" and "queued" not in status.values():
            yield "NewTurn", dict(s, phase="working")
