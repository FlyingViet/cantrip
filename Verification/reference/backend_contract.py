"""Reference judge for the backend contract (`Specs/turn-events/backend-contract.v1.json`).

BackendContractXCTests replays every case through the real adapters and records what each turn
came to (`backend_contract.json`); this judges those outcomes again, from the contract and the
capability table, without the suite's own code. A case passes when its outcome meets `expect`, or,
where the table gives a reason instead of `true`, meets `whenUnsupported` and not `expect`.

An outcome: {"text", "thinking", "ends": [{"kind", "message"}], "endsLast", "reasons":
[{"reason", "code", "message", "beforeEnd"}], "tools": [{"id",
"state", "command", "output"}], "usage": [{"input", "cached", "output", "complete"}], "limits":
[{"code", "lifts", "beforeEnd"}], "steer", "image"}.
"""

from __future__ import annotations

from typing import Dict, List, Optional


def _reason_broken(expect: dict, kind: str, reasons: List[dict]) -> Optional[str]:
    """One reason for the end, right before it, that says what the case expects."""
    if len(reasons) != 1:
        return f"{len(reasons)} reasons for the end, not one"
    given = reasons[0]
    if not given["beforeEnd"]:
        return "the reason isn't right before the end"
    want = expect.get("reason", "finished" if expect.get("terminal") == "done" else None)
    if want is not None and given["reason"] not in ([want] if isinstance(want, str) else want):
        return f"the reason is {given['reason']}, not {want}"
    if kind == "failure" and (given["reason"] == "finished" or not given["message"].strip()):
        return "the failure is called finished, or its reason has no message"
    if expect.get("reasonText", "") not in given["message"]:
        return f"the reason's message is \"{given['message'][:120]}\", without \"{expect['reasonText']}\""
    return None


def _broken(expect: dict, outcome: dict, delivery: Optional[str]) -> Optional[str]:
    """The first part of `expect` the outcome doesn't meet."""
    ends = outcome["ends"]
    kinds = [e["kind"] for e in ends]
    if len(kinds) != 1 or kinds[0] != expect.get("terminal", kinds[0]):
        return f"ended with {kinds}, not one {expect.get('terminal', 'end')}"
    if not outcome["endsLast"]:
        return "events came after the end"
    message = ends[0]["message"]
    if kinds == ["failure"] and not message.strip():
        return "the failure says nothing"
    if expect.get("failureContains", "") not in message:
        return f"the failure is \"{message[:120]}\", without \"{expect['failureContains']}\""
    why = _reason_broken(expect, kinds[0], outcome.get("reasons") or [])
    if why:
        return why
    for field in ("text", "thinking"):
        if field in expect and outcome[field] != expect[field]:
            return f"{field} is {outcome[field]!r}, not {expect[field]!r}"
    if "tool" in expect:
        want, tools = expect["tool"], outcome["tools"]
        if not tools or len({t["id"] for t in tools}) != 1 or tools[0]["state"] != "running":
            return "not one tool call that starts as running"
        if tools[-1]["state"] != want["state"]:
            return f"the call ends as {tools[-1]['state']}, not {want['state']}"
        if "command" in want and tools[0]["command"] != want["command"]:
            return f"the command is {tools[0]['command']!r}, not {want['command']!r}"
        if want.get("outputContains", "") not in (tools[-1]["output"] or ""):
            return f"the output is {tools[-1]['output']!r}, without {want['outputContains']!r}"
    if "usage" in expect:
        reports = outcome["usage"]
        sums = {key: sum(r[key] for r in reports) for key in expect["usage"]}
        if not reports or sums != expect["usage"] or not all(r["complete"] for r in reports):
            return f"usage adds up to {sums} in {len(reports)} reports, not {expect['usage']}"
    limits = outcome["limits"]
    if expect.get("reason") != "usageLimit" and len(limits) != (1 if expect.get("usageLimit") else 0):
        return f"{len(limits)} usage limit reports"
    if limits and not (limits[0]["code"] and limits[0]["lifts"] and limits[0]["beforeEnd"]):
        return "the usage limit has no code or lift time, or came after the end"
    if "steered" in expect and outcome["steer"] != ("accepted" if expect["steered"] else "notSent"):
        return f"the message sent during the turn was {outcome['steer']}"
    if "imageReadable" in expect and ((outcome["image"] is not None) != expect["imageReadable"]
                                      or expect["imageReadable"] and outcome["image"] != delivery):
        return f"the image went as {outcome['image']}, declared {delivery}"
    return None


def problem(case: dict, declared: dict, outcome: Optional[dict]) -> Optional[str]:
    if outcome is None:
        return "no recorded outcome"
    says, delivery = declared.get(case["item"]), declared.get("imageDelivery")
    if says is True:
        return _broken(case["expect"], outcome, delivery)
    if not isinstance(says, str) or not says.strip():
        return f"`{case['item']}` is not declared"
    if "whenUnsupported" not in case:
        return f"the contract doesn't let a backend leave `{case['item']}` out"
    if _broken(case["expect"], outcome, delivery) is None:
        return "declared unsupported, but it works"
    return _broken(case["whenUnsupported"], outcome, delivery)


def problems(contract: dict, table: dict, outcomes: Dict[str, dict]) -> List[str]:
    """Every backend and case that doesn't keep the contract."""
    out = [f"{name}: not in the capability table" for name in sorted(set(outcomes) - set(table["backends"]))]
    for name, declared in table["backends"].items():
        for case in contract["cases"]:
            why = problem(case, declared, (outcomes.get(name) or {}).get(case["id"]))
            if why:
                out.append(f"{name} {case['id']}: {why}")
    return out


def accepted_defects(contract: dict, table: dict, outcomes: Dict[str, dict], defects: List[dict]) -> List[str]:
    """The defects this judge would miss: each is the real outcome with what the old adapter got
    wrong put back, and must be the only thing that fails."""
    missed = []
    for defect in defects:
        name, case = defect["backend"], defect["case"]
        real = (outcomes.get(name) or {}).get(case)
        if real is None:
            missed.append(f"{name} {case}: no recorded outcome")
            continue
        before = dict(outcomes, **{name: dict(outcomes[name], **{case: dict(real, **defect["outcome"])})})
        found = problems(contract, table, before)
        if len(found) != 1 or not found[0].startswith(f"{name} {case}: "):
            missed.append(f"{name} {case}: {found or 'accepted'}")
    return missed
