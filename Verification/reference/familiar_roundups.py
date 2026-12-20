"""Reference for when Familiar notifies and what Pip's round-ups carry.

Written from the owner's rules, not from the Swift:
- at most `limit` notifications a calendar day per island, and none in quiet hours
  (from `quiet_start` to `quiet_end`, 22 to 8);
- a bot set to `knock` notifies an urgent note at once while the day's budget allows it;
  otherwise, and always for a bot set to `roundUps`, the note is held; a `quiet` bot's note is kept
  in the app only;
- the morning round-up (first tick at or after `quiet_end` outside quiet hours, once a day) carries
  every held note and is one notification when it has any; the evening round-up (first tick at or
  after `quiet_start` inside quiet hours, once a day) is shown in the app only and leaves the notes
  held for the morning.

Each event is {"day", "minute", "kind": "tick" | "note", "autonomy"}; the reference returns the outcome
the implementation must have recorded for it.
"""

from __future__ import annotations

from typing import Dict, List

QUIET_START = 22
QUIET_END = 8
LIMIT = 3


def _quiet(hour: int, start: int, end: int) -> bool:
    if start == end:
        return False
    return start <= hour < end if start < end else (hour >= start or hour < end)


def outcomes(events: List[dict], start: int = QUIET_START, end: int = QUIET_END, limit: int = LIMIT,
             hold_for_round_ups: bool = True) -> List[Dict]:
    """`hold_for_round_ups=False` is the behaviour before round-ups: notes that couldn't notify were
    simply not delivered, and nothing ran at 8 AM or 10 PM."""
    sent: Dict[int, int] = {}
    held = 0
    last_morning = last_evening = None
    out = []

    def claim(day: int, hour: int) -> bool:
        if limit <= 0 or _quiet(hour, start, end) or sent.get(day, 0) >= limit:
            return False
        sent[day] = sent.get(day, 0) + 1
        return True

    for e in events:
        day, hour = e["day"], e["minute"] // 60
        quiet = _quiet(hour, start, end)
        if e["kind"] == "note":
            level = e["autonomy"]
            if level == "quiet":
                out.append({"outcome": "kept"})
            elif level == "knock" and claim(day, hour):
                out.append({"outcome": "notify"})
            elif hold_for_round_ups:
                held += 1
                out.append({"outcome": "held"})
            else:
                out.append({"outcome": "kept"})
            continue
        if not hold_for_round_ups:
            out.append({"roundUp": None})
        elif not quiet and hour >= end and last_morning != day:
            last_morning = day
            notes, held = held, 0
            out.append({"roundUp": "morning", "notes": notes, "pushed": notes > 0 and claim(day, hour)})
        elif quiet and hour >= start and last_evening != day:
            last_evening = day
            out.append({"roundUp": "evening", "notes": held, "pushed": False})
        else:
            out.append({"roundUp": None})
    return out


def mismatches(rows: List[dict], **variant) -> List[dict]:
    want = outcomes([r["event"] for r in rows], **variant)
    return [{"event": r["event"], "implementation": r["result"], "reference": w}
            for r, w in zip(rows, want) if r["result"] != w]
