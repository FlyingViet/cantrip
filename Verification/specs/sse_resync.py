"""Executable form of Specs/tla/SSEResyncReplay.tla.

`broken=True` reproduces the negative-control model: a reconnect whose cursor fell off the
in-memory ring replays whatever the ring still holds (a gapped replay) instead of resyncing.
"""

from __future__ import annotations


def merge_chunk(delivered, k):
    return delivered if k <= len(delivered) else delivered + (k,)


def merge_many(delivered, chunks):
    for k in chunks:
        delivered = merge_chunk(delivered, k)
    return delivered


def seq_range(lo, hi):
    return tuple(range(lo, hi + 1))


class SSEResyncReplay:
    name = "SSEResyncReplay"

    def __init__(self, max_seq: int = 5, ring_cap: int = 2, max_replay_gap: int = 3, broken: bool = False):
        self.max_seq, self.ring_cap, self.max_gap, self.broken = max_seq, ring_cap, max_replay_gap, broken
        self.invariants = {
            "CursorNeverExceedsPublished": lambda s: s["clientCursor"] <= s["publishedSeq"],
            "NoGappedReplay": lambda s: s["lastCatchUpKind"] != "replay" or (
                len(s["lastReplaySeqs"]) > 0
                and all(b == a + 1 for a, b in zip(s["lastReplaySeqs"], s["lastReplaySeqs"][1:]))),
            "NoLostOrDuplicatedEvents": lambda s: all(v == i + 1 for i, v in enumerate(s["clientDelivered"])),
            "LiveClientMatchesHostTranscript": lambda s: s["clientMode"] != "live" or (
                not s["resyncPending"] and s["clientCursor"] == s["publishedSeq"]
                and s["clientDelivered"] == seq_range(1, s["publishedSeq"])),
        }

    def init(self):
        return {
            "publishedSeq": 0, "ringFloor": 1, "durableAvailable": False, "clientMode": "live",
            "resyncPending": False, "clientCursor": 0, "clientDelivered": (), "resyncSnapBase": 0,
            "resyncBuffer": (), "lastCatchUpKind": "none", "lastReplaySeqs": (),
        }

    def _resync(self, s):
        return dict(s, clientMode="resyncing", resyncPending=True, resyncSnapBase=s["publishedSeq"],
                    resyncBuffer=(), lastCatchUpKind="resync", lastReplaySeqs=())

    def reconnect(self, s):
        published, cursor = s["publishedSeq"], s["clientCursor"]
        if s["resyncPending"]:
            return self._resync(s)
        if cursor == published:
            return dict(s, clientMode="live", resyncPending=False, lastCatchUpKind="empty", lastReplaySeqs=())
        if published - cursor > self.max_gap:
            return self._resync(s)
        in_ring = published > 0 and s["ringFloor"] <= cursor + 1
        if in_ring or s["durableAvailable"]:
            frames = seq_range(cursor + 1, published)
            return dict(s, clientMode="live", resyncPending=False, clientCursor=published,
                        clientDelivered=merge_many(s["clientDelivered"], frames),
                        lastCatchUpKind="replay", lastReplaySeqs=frames)
        if self.broken:
            frames = seq_range(max(s["ringFloor"], cursor + 1), published)
            return dict(s, clientMode="live", resyncPending=False, clientCursor=published,
                        clientDelivered=merge_many(s["clientDelivered"], frames),
                        lastCatchUpKind="replay", lastReplaySeqs=frames)
        return self._resync(s)

    def next(self, s):
        if s["publishedSeq"] < self.max_seq:
            nxt_seq = s["publishedSeq"] + 1
            nxt = dict(s, publishedSeq=nxt_seq, ringFloor=max(1, nxt_seq - self.ring_cap + 1))
            if s["clientMode"] == "live":
                nxt.update(clientCursor=nxt_seq, clientDelivered=merge_chunk(s["clientDelivered"], nxt_seq))
            elif s["clientMode"] == "resyncing":
                nxt.update(resyncBuffer=s["resyncBuffer"] + (nxt_seq,))
            yield "PublishDelta", nxt
        yield "ToggleDurableStore", dict(s, durableAvailable=not s["durableAvailable"])
        if s["clientMode"] in ("live", "resyncing"):
            yield "ClientDisconnect", dict(s, clientMode="disconnected", resyncBuffer=())
        if s["clientMode"] == "disconnected":
            yield "ClientReconnect", self.reconnect(s)
        if s["clientMode"] == "resyncing":
            for snap in range(s["resyncSnapBase"], s["publishedSeq"] + 1):
                yield "CompleteResyncSnapshot", dict(
                    s, clientMode="live", resyncPending=False, clientCursor=s["publishedSeq"],
                    clientDelivered=merge_many(seq_range(1, snap), s["resyncBuffer"]), resyncBuffer=())
