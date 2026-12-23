"""Reference for SSE catch-up window selection (`RemoteSSEBroker.catchUpLocked`, ring only).

Frames are numbered 1..published in publish order; the in-memory ring keeps the newest
`ring_cap` of them. A reconnect at `cursor` (the last frame the client has) gets either the
exact contiguous frames after the cursor or a resync, never a gapped replay. A cursor past the
last frame was given out by a device the tab no longer runs on: a resync too. Durable SQLite
replay is outside this reference (the session has no stored rows here).
"""

from __future__ import annotations


def select(published: int, ring_cap: int, max_gap: int, cursor: int, frame_budget=None) -> dict:
    if cursor > published:
        return {"kind": "resync", "reason": "ahead", "latest": published}
    if cursor == published:
        return {"kind": "replay", "frames": []}
    if published - cursor > max_gap:
        return {"kind": "resync", "reason": "gap", "latest": published}
    oldest_kept = max(1, published - ring_cap + 1)
    if oldest_kept > cursor + 1:
        return {"kind": "resync", "reason": "truncated", "latest": published}
    frames = list(range(cursor + 1, published + 1))
    if frame_budget is not None and len(frames) > frame_budget:
        return {"kind": "resync", "reason": "budget", "latest": published}
    return {"kind": "replay", "frames": frames}


def select_ring_tail_bug(published: int, ring_cap: int, max_gap: int, cursor: int, frame_budget=None) -> dict:
    """Deliberately broken: replays whatever the ring still holds, even when frames between the
    cursor and the ring's oldest frame are gone (the stale-tab catch-up loss)."""
    if cursor >= published:
        return {"kind": "replay", "frames": []}
    oldest_kept = max(1, published - ring_cap + 1)
    return {"kind": "replay", "frames": list(range(max(cursor + 1, oldest_kept), published + 1))}
