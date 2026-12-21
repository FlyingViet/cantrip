"""Reference for context checkpoints: when a long turn's segment is checkpointed, and what a
checkpointed turn must show.

Written from the rule, not from the Swift. A turn sends its whole context again with every model
call, so a long segment is cut once its context passes a ceiling: the agent writes a checkpoint,
and the same run continues in a new session that holds the checkpoint and the original request.
A segment is never cut before it has run `minToolCalls` tool calls. Three backstops (tool calls,
input tokens, wall time) cut a segment whose context stays under the ceiling, but only while that
context is at least the floor: replacing a small context saves nothing.
"""

from __future__ import annotations

from typing import Callable, List

REASONS = ("context", "toolCalls", "inputTokens", "wallTime")


def due(row: dict) -> str:
    if not row["enabled"]:
        return "none"
    context = row.get("contextTokens")
    if context is None or row["toolCalls"] < row["minToolCalls"]:
        return "none"
    if context >= row["contextCeiling"]:
        return "context"
    if context < row["floorTokens"]:
        return "none"
    if row["toolCalls"] >= row["maxToolCalls"]:
        return "toolCalls"
    if row["inputTokens"] >= row["maxInputTokens"]:
        return "inputTokens"
    if row["wallSeconds"] >= row["maxWallSeconds"]:
        return "wallTime"
    return "none"


def due_by_backstops_only(row: dict) -> str:
    """The rule without its context ceiling: tool calls, input tokens and wall time alone. On a
    backend that compacts by itself near its own limit this cuts nothing the backend did not."""
    if not row["enabled"]:
        return "none"
    if row["toolCalls"] >= row["maxToolCalls"]:
        return "toolCalls"
    if row["inputTokens"] >= row["maxInputTokens"]:
        return "inputTokens"
    if row["wallSeconds"] >= row["maxWallSeconds"]:
        return "wallTime"
    return "none"


def decision_mismatches(rows: List[dict], rule: Callable[[dict], str] = due) -> List[dict]:
    out = []
    for row in rows:
        want = rule(row)
        if row["reason"] != want:
            out.append({"case": {k: v for k, v in row.items() if k != "reason"},
                        "implementation": row["reason"], "reference": want})
    return out


def turn_violations(turn: dict) -> List[str]:
    """What a long turn's recording must show once it passed the ceiling at least once."""
    out = []
    sessions = turn.get("sessions", 0)
    segments = turn.get("segments") or []
    switches = turn.get("switches") or []
    continuations = turn.get("continuations") or []
    if sessions < 2:
        out.append(f"the turn ran in {sessions} session(s): it was never continued in a fresh context")
    if len(segments) != sessions:
        out.append(f"{len(segments)} segments recorded for {sessions} sessions")
    if [s.get("index") for s in segments] != list(range(len(segments))):
        out.append("segment indexes are not 0, 1, 2, ...")
    if sum(s.get("toolCalls", 0) for s in segments) != turn.get("toolCalls"):
        out.append("the segments' tool calls do not add up to the turn's")
    for segment in segments[:-1]:
        if segment.get("endedBy") not in REASONS:
            out.append(f"segment {segment.get('index')} ended without a reason")
        if segment.get("toolCalls", 0) < turn["minToolCalls"]:
            out.append(f"segment {segment.get('index')} was cut after {segment.get('toolCalls')} tool calls")
    if segments and segments[-1].get("endedBy") is not None:
        out.append("the segment the turn finished in is marked as checkpointed")
    if len(switches) != max(0, sessions - 1):
        out.append(f"{len(switches)} context switches recorded for {sessions} sessions")
    for switch in switches:
        if switch["contextBefore"] < turn["contextCeiling"]:
            out.append(f"segment {switch['segment']} began before the context reached the ceiling")
        if switch["firstContext"] * 2 >= switch["contextBefore"]:
            out.append(f"segment {switch['segment']} starts at {switch['firstContext']} tokens after "
                       f"{switch['contextBefore']}: not a fresh context")
    if len(continuations) != max(0, sessions - 1):
        out.append(f"{len(continuations)} continuation prompts recorded for {sessions} sessions")
    for index, held in enumerate(continuations, start=1):
        for key in ("holdsGoal", "holdsOpenWaits", "holdsNextSteps", "holdsUnresolved", "holdsRegisteredWait", "holdsRequest"):
            if not held.get(key):
                out.append(f"segment {index}'s first prompt lacks {key[5:]}")
    if turn.get("inputTokens", 0) >= turn.get("singleContextInputTokens", 0):
        out.append("the turn's input tokens are no lower than on one context")
    return out


def on_one_context(turn: dict) -> dict:
    """The same turn as a host without checkpoints leaves it: one session, nothing switched."""
    broken = dict(turn)
    broken.update(sessions=1, switches=[], continuations=[], inputTokens=turn["singleContextInputTokens"],
                  segments=[{"index": 0, "toolCalls": turn["toolCalls"]}])
    return broken


def guard_violations(recording: dict) -> List[str]:
    """A held lease puts the checkpoint off; a checkpoint the agent worked past is not used; an
    incomplete checkpoint never costs the context."""
    out = []
    lease = recording.get("lease") or {}
    if lease.get("requestsWhileHeld") != 0:
        out.append(f"{lease.get('requestsWhileHeld')} checkpoint request(s) while the tab held a lease")
    if lease.get("contextWhileHeld", 0) < lease.get("contextCeiling", 1):
        out.append("the lease recording never reached the ceiling, so it shows nothing")
    if lease.get("checkpointsAfterRelease", 0) < 1:
        out.append("no checkpoint after the lease was released")
    stale = recording.get("stale") or {}
    if stale.get("stepsAfterCheckpoint", 0) < 1:
        out.append("the stale-checkpoint recording has no step after the checkpoint, so it shows nothing")
    if stale.get("sessions") != 1:
        out.append("a checkpoint the agent had worked past started a new session")
    incomplete = recording.get("incomplete") or {}
    if incomplete.get("sessionsAfterTwoIncomplete") != 1:
        out.append("a context was replaced without a complete checkpoint")
    if incomplete.get("sessionsAfterRepair", 0) < 2:
        out.append("a checkpoint completed on the second try was not used")
    return out
