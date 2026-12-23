"""Executable form of Specs/tla/SSERemoteOwner.tla (a client's stream while the tab changes its device).

`broken=True` goes on with the numbers of the copy and tells a client that is ahead that it has everything.
"""

from __future__ import annotations


class SSERemoteOwner:
    name = "SSERemoteOwner"

    def __init__(self, max_events: int = 4, max_owners: int = 3, ring_cap: int = 2, max_replay_gap: int = 3,
                 leap: int = 6, lag: int = 1, broken: bool = False):
        self.max_events, self.max_owners, self.ring_cap = max_events, max_owners, ring_cap
        self.max_gap, self.leap, self.lag, self.broken = max_replay_gap, leap, lag, broken
        self.invariants = {
            "LiveClientHasTheTab": lambda s: s["mode"] != "live" or (s["got"] == s["host"] and s["cursor"] == s["last"]),
            "NumbersRise": lambda s: all(a[1] < b[1] for a, b in zip(s["host"], s["host"][1:])),
            "NoEventTwice": lambda s: len(set(s["got"])) == len(s["got"]),
        }

    def init(self):
        return dict(owner=1, host=(), last=0, ring=0, shipped=0, durable=True, mode="live", cursor=0, got=(), held=())

    def reconnect(self, s):
        cursor, last = s["cursor"], s["last"]
        missed = tuple(e for e in s["host"] if e[1] > cursor)
        if cursor == last or (cursor > last and self.broken):
            return dict(s, mode="live", held=())
        if cursor < last and last - cursor <= self.max_gap and (0 < s["ring"] >= len(missed) or s["durable"]):
            return dict(s, mode="live", cursor=last, got=s["got"] + missed, held=())
        return dict(s, mode="resyncing", held=())

    def next(self, s):
        host, last, live = s["host"], s["last"], s["mode"] == "live"
        if len(host) < self.max_events:
            e = (s["owner"], last + 1)
            yield "Publish", dict(s, host=host + (e,), last=last + 1, ring=min(s["ring"] + 1, self.ring_cap),
                                  cursor=last + 1 if live else s["cursor"], got=s["got"] + (e,) if live else s["got"],
                                  held=s["held"] + (e,) if s["mode"] == "resyncing" else s["held"])
        if s["shipped"] != len(host):
            yield "Ship", dict(s, shipped=len(host))
        yield "Toggle", dict(s, durable=not s["durable"])
        cut = dict(mode="disconnected", held=())
        if s["owner"] < self.max_owners:
            yield "Move", dict(s, owner=s["owner"] + 1, ring=0, shipped=len(host), **cut)
            for known in range(max(0, last - self.lag), last + 1):
                kept = host[:s["shipped"]]
                goes_on = (kept[-1][1] if kept else 0) if self.broken else known + self.leap
                yield "Lose", dict(s, owner=s["owner"] + 1, host=kept, last=goes_on, ring=0, **cut)
        if s["mode"] != "disconnected":
            yield "Disconnect", dict(s, **cut)
        else:
            yield "Reconnect", self.reconnect(s)
        if s["mode"] == "resyncing":
            yield "Snapshot", dict(s, mode="live", cursor=last, got=host, held=())
