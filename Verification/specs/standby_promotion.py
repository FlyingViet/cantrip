"""Executable form of Specs/tla/StandbyPromotion.tla (`ClusterKernel.copy`, `apply`, `promote`, `divergence` and
`ClusterSuccession.refusal`).

`broken=True` steps down without keeping what only this device had.
"""

from __future__ import annotations

REMOVAL = 0


def _set(values, index, value):
    return values[:index] + (value,) + values[index + 1:]


class StandbyPromotion:
    name = "StandbyPromotion"

    def __init__(self, max_epoch: int = 4, writes=(1, 2, 3), broken: bool = False):
        self.max_epoch, self.writes, self.broken = max_epoch, tuple(writes), broken

        def lost(s):
            return any(all(w not in s["kernel"][i] and w not in s["snapshot"][i] for i in (0, 1)) for w in s["written"])

        self.invariants = {
            "NoSilentLoss": lambda s: not lost(s),
            "OneCoordinatorOnceHealed": lambda s: not all(self._coordinates(s, i) for i in (0, 1)) or self._rank(s, 0) != self._rank(s, 1),
            "RevocationSurvivesPromotion": lambda s: not s["missed"],
            "RevocationNotForgotten": lambda s: not s["phone"] or any(s["revoked"][i] or REMOVAL in s["snapshot"][i] for i in (0, 1)),
            "RunnerObeysNewest": lambda s: not s["obeyed"],
        }

    @staticmethod
    def _coordinates(s, i):
        return s["up"][i] and s["holder"][i] == i + 1

    @staticmethod
    def _rank(s, i):
        return (s["epoch"][i], s["holder"][i])

    def init(self):
        none = frozenset()
        return dict(epoch=(1, 1), holder=(1, 1), up=(True, True), linked=True, kernel=(none, none), snapshot=(none, none),
                    written=none, revoked=(False, False), phone=False, runner=(1, 1), obeyed=False, missed=False)

    def next(self, s):
        yield "Link", dict(s, linked=not s["linked"])
        for i in (0, 1):
            d, o = i + 1, 1 - i
            leads, epoch, kernel, revoked = self._coordinates(s, i), s["epoch"][i], s["kernel"], s["revoked"]
            left = [w for w in self.writes if w not in s["written"]]
            if leads and left:
                w = min(left)
                yield f"Write({d})", dict(s, written=s["written"] | {w}, kernel=_set(kernel, i, kernel[i] | {w}))
            if leads and not s["phone"]:
                yield f"Revoke({d})", dict(s, revoked=_set(revoked, i, True), phone=True)
            if leads and s["up"][o] and s["linked"] and self._rank(s, i) == self._rank(s, o):
                yield f"Copy({d})", dict(s, kernel=_set(kernel, o, kernel[i]), revoked=_set(revoked, o, revoked[i]))
            yield (f"Fail({d})" if s["up"][i] else f"Return({d})"), dict(s, up=_set(s["up"], i, not s["up"][i]))
            if s["up"][i] and s["holder"][i] != d and epoch < self.max_epoch and not (s["linked"] and s["up"][o]):
                yield f"Promote({d})", dict(s, epoch=_set(s["epoch"], i, epoch + 1), holder=_set(s["holder"], i, d),
                                            revoked=_set(revoked, i, revoked[i] or s["phone"]))
            if s["linked"] and all(s["up"]) and self._rank(s, o) > self._rank(s, i):
                own = kernel[i] - kernel[o] | (frozenset({REMOVAL}) if revoked[i] and not revoked[o] else frozenset())
                yield f"Settle({d})", dict(
                    s, snapshot=s["snapshot"] if self.broken else _set(s["snapshot"], i, s["snapshot"][i] | own),
                    kernel=_set(kernel, i, kernel[o]), epoch=_set(s["epoch"], i, s["epoch"][o]),
                    holder=_set(s["holder"], i, s["holder"][o]), revoked=_set(revoked, i, revoked[o]))
            if leads:
                yield f"Command({d})", s if s["runner"] > (epoch, d) else dict(s, runner=(epoch, d))
