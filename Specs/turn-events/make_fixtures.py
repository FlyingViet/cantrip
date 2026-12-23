#!/usr/bin/env python3
"""Writes the shared turn-event fixtures in `fixtures/`.

Each scenario is a normalized event stream. The reference engine
(`Verification/reference/turn_contract.py`) fills in the decisions and segments, and every
scenario also states by hand which decisions it must show (`must`): the script refuses to write
a fixture whose reference decisions are not exactly those. The Swift tests and the Windows
`npm test` replay the written files.

    python3 Specs/turn-events/make_fixtures.py           # rewrite fixtures/
    python3 Specs/turn-events/make_fixtures.py --check   # fail if fixtures/ is out of date
"""

from __future__ import annotations

import json
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parents[1] / "Verification"))

from reference import turn_contract as reference  # noqa: E402

CONTRACT = reference.load_contract()

NATIVE = {"noteDelivery": "midTurn", "contextUsage": "reported", "sessionReset": "native", "backgroundWork": "tracked"}
TOOL_RESULT = {"noteDelivery": "toolResult", "contextUsage": "estimated", "sessionReset": "native", "backgroundWork": "none"}
NO_CHANNEL = {"noteDelivery": "none", "contextUsage": "reported", "sessionReset": "native", "backgroundWork": "none"}
NO_RESET = {"noteDelivery": "midTurn", "contextUsage": "reported", "sessionReset": "none", "backgroundWork": "none"}

# Small thresholds keep the streams short; `defaults-at-scale` runs the contract's own.
SMALL = {"contextTokens": 1000, "minToolCalls": 4, "toolCalls": 12, "inputTokens": 100000, "wallSeconds": 600,
         "floorTokens": 500, "retrySpacing": 3, "maxRequestsPerSegment": 2}

GOOD = ("Stopping here.\n\n```cantrip-checkpoint\nGoal: run every step and report\nState: the first steps are done\n"
        "Open waits: none\nNext steps: run the next step\nEvidence: each step printed ok\nWorkspace: the tab's folder\n"
        "Unresolved: none\n```\n")
PARTIAL = "```cantrip-checkpoint\nGoal: run every step and report\nState: the first steps are done\n```\n"


class Stream:
    def __init__(self):
        self.steps = []
        self.at = 0.0
        self.count = 0

    def add(self, event, at=None):
        if at is not None:
            self.at = at
        step = {"event": event}
        if at is not None:
            step["at"] = at
        self.steps.append(step)
        return self

    def call(self, tokens, **extra):
        return self.add({"type": "modelCall", "inputTokens": tokens, **extra})

    def step(self, tokens, safe=None, subagent=False, estimated=False, at=None):
        """One model call, then one tool call with its safe point."""
        self.count += 1
        ident = f"t{self.count}"
        extra = {"estimated": True} if estimated else {}
        self.add({"type": "modelCall", "inputTokens": tokens, **extra}, at)
        self.add({"type": "toolStarted", "id": ident, **({"subagent": True} if subagent else {})})
        if not subagent:
            self.add({"type": "safePoint", **(safe or {})})
        return self

    def end_tool(self, state="succeeded"):
        return self.add({"type": "toolEnded", "id": f"t{self.count}", "state": state})

    def steps_at(self, tokens, times, **kwargs):
        for _ in range(times):
            self.step(tokens, **kwargs).end_tool()
        return self

    def sent(self):
        return self.add({"type": "noteDelivery", "state": "sent"})

    def text(self, text):
        return self.add({"type": "text", "text": text})

    def end(self, **extra):
        return self.add({"type": "turnEnded", **extra})

    def reset(self):
        return self.add({"type": "sessionReset"})

    def hold(self, why):
        return self.add({"type": "hold", "why": why})


def scenarios():
    out = []

    def scenario(name, about, stream, must, capabilities=NATIVE, policy=SMALL, checkpoints=0):
        out.append({"name": name, "about": about, "capabilities": capabilities, "policy": policy,
                    "stream": stream, "must": must, "checkpoints": checkpoints})

    s = Stream().steps_at(400, 3)
    s.step(1200).end_tool()          # 4th tool call, context over the ceiling: asked here
    s.sent().text(GOOD).end().reset()
    s.steps_at(300, 2).text("All steps ran.").end()
    scenario("context-ceiling-native",
             "A long segment passes the context ceiling: the request goes into the turn, the agent writes its "
             "checkpoint, the session is replaced and the turn finishes in a second segment.",
             s, ["request:context:midTurn", "switch:context:1", "checkpointWritten:context:1", "finish"], checkpoints=1)

    moving = {**SMALL, "enabled": False, "moving": True}
    s = Stream().step(None).sent().end_tool().text(GOOD).end().reset().text("Finished.").end()
    scenario("move-asks-at-the-first-step",
             "The tab waits to move: it is asked at the first step, on a small context of unknown size and with "
             "checkpoints for long turns switched off.",
             s, ["request:move:midTurn", "switch:move:1", "checkpointWritten:move:1", "finish"],
             policy=moving, checkpoints=1)

    s = Stream()
    for _ in range(3):                             # more often than maxRequestsPerSegment
        s.step(300, safe={"backgroundWork": True}).end_tool().steps_at(300, 2)
    s.step(300).sent().end_tool().text("All done.").end()
    scenario("move-is-asked-until-it-can-be",
             "Background work puts a move off; it is asked again every `retrySpacing` calls, and a turn that ends "
             "instead just ends.",
             s, ["defer:move:backgroundWork", "defer:move:backgroundWork", "defer:move:backgroundWork",
                 "request:move:midTurn", "finish"], policy=moving)

    s = Stream().steps_at(5000, 3).text("Done.").end()
    scenario("short-turn-is-never-cut",
             "A large context on a short turn: fewer tool calls than the minimum, so nothing is asked.",
             s, ["finish"])

    s = Stream().steps_at(400, 3)
    s.step(1200).hold("lease").end_tool()          # due, but the tab holds a lease
    s.steps_at(1300, 2)                            # inside the retry spacing: not asked
    s.step(1400).sent().end_tool()                 # asked again once the spacing has passed
    s.text(GOOD).end().reset().text("Finished.").end()
    scenario("lease-defers-the-request",
             "A lease is held when the checkpoint falls due: it is put off, not dropped, and asked again "
             "`retrySpacing` tool calls later.",
             s, ["request:context:midTurn", "defer:context:lease", "request:context:midTurn", "switch:context:1",
                 "checkpointWritten:context:1", "finish"], checkpoints=1)

    s = Stream().steps_at(400, 3)
    s.step(1200, safe={"backgroundWork": True}).end_tool()
    s.steps_at(1300, 2)
    s.step(1400, safe={"pendingInput": True}).end_tool()
    s.steps_at(1500, 2)
    s.step(1600).sent().end_tool()
    s.text(GOOD).end(backgroundWork=True)          # written, but work outlived the turn: context kept
    s.text("Carrying on.").steps_at(1700, 1).end()
    scenario("background-work-and-pending-input",
             "Background work or a waiting user message puts the request off; a checkpoint written while "
             "background work is still alive is not used.",
             s, ["defer:context:backgroundWork", "defer:context:pendingInput", "request:context:midTurn",
                 "carryOn:backgroundWork", "finish"])

    s = Stream().steps_at(400, 3)
    s.step(1200).sent().end_tool()
    s.text(GOOD).text("One more step fits.")
    s.step(1250).end_tool()                        # a step after the checkpoint: it is stale
    s.text("All steps ran.").end()
    scenario("checkpoint-the-agent-worked-past",
             "The agent wrote a checkpoint and then carried on with the task: the checkpoint is stale and the "
             "turn's end is the end of the run.",
             s, ["request:context:midTurn", "finish"])

    s = Stream().steps_at(400, 3)
    s.step(1200).sent().end_tool()
    s.text(PARTIAL).end()
    s.text(GOOD).end().reset().text("Finished.").end()
    scenario("incomplete-then-repaired",
             "A checkpoint without its required parts is asked for once more in the same session; the complete "
             "one is used.",
             s, ["request:context:midTurn", "repair:Open waits,Next steps", "switch:context:1",
                 "checkpointWritten:context:1", "finish"], checkpoints=1)

    s = Stream().steps_at(400, 3)
    s.step(1200).sent().end_tool()
    s.text(PARTIAL).end().text(PARTIAL).end()
    s.steps_at(1500, 5).text("Finished.").end()    # still over the ceiling: never asked again
    scenario("incomplete-twice-keeps-the-context",
             "Two incomplete checkpoints: the context is never replaced without a usable one, and the rest of "
             "the run is left alone.",
             s, ["request:context:midTurn", "repair:Open waits,Next steps", "carryOn:incomplete", "finish"])

    s = Stream().steps_at(400, 3)
    s.step(1200).sent().end_tool()
    s.text("Everything is done.\n\nSummary: finished early.").end()
    scenario("task-finishes-when-asked",
             "Asked for a checkpoint, the agent finishes the task instead.",
             s, ["request:context:midTurn", "finish"])

    s = Stream().steps_at(400, 3)
    s.step(1200).sent().end_tool()
    s.steps_at(1250, 3)                            # three more steps: the request is overdue
    s.steps_at(1300, 2)
    s.step(1350).sent().end_tool()                 # second and last request of the segment
    s.steps_at(1400, 7).text("Finished.").end()
    scenario("ignored-request-lapses",
             "The agent keeps working past the request: it lapses after `retrySpacing` tool calls, is asked "
             "again, and no more than `maxRequestsPerSegment` times.",
             s, ["request:context:midTurn", "lapse", "request:context:midTurn", "lapse", "finish"])

    s = Stream().steps_at(400, 3)
    s.step(1200).sent().add({"type": "noteDelivery", "state": "failed"}).end_tool()
    s.steps_at(1250, 2)
    s.step(1300).sent().end_tool()
    s.text(GOOD).end().reset().text("Finished.").end()
    scenario("delivery-fails-after-it-was-sent",
             "The transport refuses the note after taking it: the request lapses and is made again later.",
             s, ["request:context:midTurn", "lapse", "request:context:midTurn", "switch:context:1",
                 "checkpointWritten:context:1", "finish"], checkpoints=1)

    s = Stream().steps_at(400, 3, estimated=True)
    s.step(1200, estimated=True).end_tool()        # offered: waits for a Cantrip tool result
    s.steps_at(1250, 4, estimated=True)            # nothing more is offered while it waits
    s.sent()                                       # the relay put it in a tool result
    s.text(GOOD).end().reset()
    s.steps_at(300, 1, estimated=True).text("Finished.").end()
    scenario("tool-result-fallback",
             "A backend that takes no mid-turn input and reports no per-call usage: the request waits for the "
             "next tool result from Cantrip's MCP relay, the context size is estimated, and the segments say so.",
             s, ["request:context:toolResult", "switch:context:1", "checkpointWritten:context:1", "finish"],
             capabilities=TOOL_RESULT, checkpoints=1)

    s = Stream().steps_at(400, 3, estimated=True)
    s.step(1200, estimated=True).end_tool()
    s.steps_at(1250, 2, estimated=True).text("Finished.").end()
    scenario("tool-result-never-delivered",
             "No Cantrip tool result came before the turn ended: the offer is withdrawn and the run finishes.",
             s, ["request:context:toolResult", "finish"], capabilities=TOOL_RESULT)

    s = Stream().steps_at(5000, 8).text("Finished.").end()
    scenario("no-channel",
             "A backend with no way to hand the agent a note: nothing is asked however large the context.",
             s, ["finish"], capabilities=NO_CHANNEL)

    s = Stream().steps_at(5000, 8).text("Finished.").end()
    scenario("no-session-reset",
             "A backend whose session can't be replaced: nothing is asked.",
             s, ["finish"], capabilities=NO_RESET)

    s = Stream().steps_at(400, 3)
    s.step(1200, safe={"deliverable": False}).end_tool()   # the channel is not open this instant
    s.step(1250).sent().end_tool()                         # asked at the very next step, no spacing
    s.text(GOOD).end().reset().text("Finished.").end()
    scenario("channel-not-ready",
             "The channel can't take a note at one safe point: nothing changes and the next one asks.",
             s, ["request:context:midTurn", "switch:context:1", "checkpointWritten:context:1", "finish"], checkpoints=1)

    s = Stream().steps_at(400, 3)
    s.step(1200).sent().end_tool()
    s.text(GOOD).end().hold("lease")               # a lease taken since the request: the session stays
    s.text("Carrying on.").steps_at(1300, 3)
    s.step(1400).sent().end_tool()
    s.text(GOOD).end().reset().text("Finished.").end()
    scenario("lease-taken-before-the-switch",
             "The checkpoint is complete but the tab took a lease meanwhile: the session stays and the request "
             "comes again later in the segment.",
             s, ["request:context:midTurn", "switch:context:1", "carryOn:lease", "request:context:midTurn",
                 "switch:context:1", "checkpointWritten:context:1", "finish"], checkpoints=1)

    s = Stream().steps_at(300, 11)                 # under the floor: the backstops do not apply
    s.steps_at(600, 1)                             # 12 tool calls at a context over the floor
    s.sent().text(GOOD).end().reset()
    s.steps_at(300, 2).text("Finished.").end()
    scenario("tool-call-backstop",
             "A segment whose context stays under the ceiling is cut by the tool-call backstop, but only once "
             "its context is at least the floor.",
             s, ["request:toolCalls:midTurn", "switch:toolCalls:1", "checkpointWritten:toolCalls:1", "finish"], checkpoints=1)

    s = Stream().steps_at(600, 4, at=10)
    s.step(600, at=700).sent().end_tool()
    s.text(GOOD).end().reset().text("Finished.").add({"type": "turnEnded"}, at=760)
    scenario("wall-time-backstop",
             "A segment that has run past the wall-time backstop on a context over the floor.",
             s, ["request:wallTime:midTurn", "switch:wallTime:1", "checkpointWritten:wallTime:1", "finish"], checkpoints=1)

    s = Stream().steps_at(40000, 4)
    s.step(600).sent().end_tool()
    s.text(GOOD).end().reset().text("Finished.").end()
    scenario("input-token-backstop",
             "A segment that has re-sent its context many times, on a context under the ceiling.",
             s, ["request:inputTokens:midTurn", "switch:inputTokens:1", "checkpointWritten:inputTokens:1", "finish"],
             policy={**SMALL, "contextTokens": 90000, "inputTokens": 150000}, checkpoints=1)

    s = Stream().steps_at(400, 3)
    for _ in range(4):
        s.step(400, subagent=True).end_tool()
        s.call(9000, subagent=True)                # a subagent's own large context is not the root's
    s.steps_at(450, 2).text("Finished.").end()
    scenario("subagent-context-is-not-the-root's",
             "Model calls of subagents count as calls and input tokens, never as the root agent's context.",
             s, ["finish"])

    s = Stream().steps_at(5000, 8).text("Finished.").end()
    scenario("turned-off",
             "The setting is off: nothing is asked.",
             s, ["finish"], policy={**SMALL, "enabled": False})

    s = Stream().steps_at(60000, 39)
    s.step(181000).sent().end_tool()               # tool call 40 at 181K tokens
    s.text(GOOD).end().reset()
    s.steps_at(45000, 5).text("Finished.").end()
    scenario("defaults-at-scale",
             "The contract's own thresholds: 40 tool calls and a 180,000-token context.",
             s, ["request:context:midTurn", "switch:context:1", "checkpointWritten:context:1", "finish"], policy={}, checkpoints=1)

    s = Stream()
    s.step(400).end_tool().step(400).end_tool()
    s.add({"type": "toolStarted", "id": "t2"})     # a repeated ID is one tool call
    s.steps_at(1200, 2)                            # only 4 distinct calls here, asked at the 4th
    s.sent().text(GOOD).end().reset().text("Finished.").end()
    scenario("repeated-tool-ids-count-once",
             "A tool call reported twice is one tool call.",
             s, ["request:context:midTurn", "switch:context:1", "checkpointWritten:context:1", "finish"], checkpoints=1)

    return out


def summary(decision):
    kind = decision["type"]
    parts = [kind]
    for key in ("reason", "channel", "segment", "why"):
        if key in decision:
            parts.append(str(decision[key]))
    if "missing" in decision:
        parts.append(",".join(decision["missing"]))
    return ":".join(parts)


def build(item):
    fixture = {"name": item["name"], "about": item["about"], "contract": CONTRACT["version"],
               "capabilities": item["capabilities"], "policy": item["policy"], "steps": item["stream"].steps}
    got = reference.replay(CONTRACT, fixture)
    for step, decisions in zip(fixture["steps"], got["decisions"]):
        if decisions:
            step["decisions"] = decisions
    fixture["segments"] = got["segments"]
    fixture["checkpoints"] = got["checkpoints"]
    seen = [summary(d) for decisions in got["decisions"] for d in decisions]
    if seen != item["must"]:
        raise SystemExit(f"{item['name']}: the reference decides {seen}, the scenario says {item['must']}")
    if got["checkpoints"] != item["checkpoints"]:
        raise SystemExit(f"{item['name']}: {got['checkpoints']} checkpoint(s), the scenario says {item['checkpoints']}")
    problems = reference.fixture_problems(CONTRACT, fixture)
    if problems:
        raise SystemExit("\n".join(problems))
    return fixture


PARSE_CASES = [
    {"name": "complete", "reply": GOOD, "kind": "valid", "missing": []},
    {"name": "no block", "reply": "All done.\n\nSummary: finished.", "kind": "none", "missing": []},
    {"name": "only two parts", "reply": PARTIAL, "kind": "incomplete", "missing": ["Open waits", "Next steps"]},
    {"name": "another fence is not a checkpoint", "reply": "```text\nGoal: a\nState: b\nOpen waits: c\nNext steps: d\n```",
     "kind": "none", "missing": []},
    {"name": "the last block wins",
     "reply": PARTIAL + "\nAgain, in full:\n\n" + GOOD, "kind": "valid", "missing": []},
    {"name": "an empty required part is missing",
     "reply": "```cantrip-checkpoint\nGoal: g\nState:\nOpen waits: none\nNext steps: n\n```", "kind": "incomplete",
     "missing": ["State"]},
    {"name": "parts run over several lines and headings ignore case",
     "reply": "``` cantrip-checkpoint\ngoal: first line\n  second line\nSTATE: s\nopen waits: none\nNext Steps: 1. a\n2. b\n```",
     "kind": "valid", "missing": [],
     "sections": {"Goal": "first line\n  second line", "State": "s", "Open waits": "none", "Next steps": "1. a\n2. b"}},
    {"name": "an unclosed block is read to the end",
     "reply": "```cantrip-checkpoint\nGoal: g\nState: s\nOpen waits: none\nNext steps: n", "kind": "valid", "missing": []},
    {"name": "indented fence", "reply": "  ```cantrip-checkpoint\n  Goal: g\n  State: s\n  Open waits: w\n  Next steps: n\n  ```",
     "kind": "valid", "missing": [], "sections": {"Goal": "g", "State": "s", "Open waits": "w", "Next steps": "n"}},
]

ESTIMATE_CASES = [0, 1, 3, 4, 5, 399, 400, 4000, 123457, 720000]


def support():
    cases = []
    for case in PARSE_CASES:
        got = reference.parse(CONTRACT, case["reply"])
        if got["kind"] != case["kind"] or got.get("missing", []) != case["missing"]:
            raise SystemExit(f"parse case {case['name']!r}: the reference reads {got}")
        if "sections" in case and got.get("sections") != case["sections"]:
            raise SystemExit(f"parse case {case['name']!r}: the reference reads sections {got.get('sections')}")
        if got["kind"] == "valid":
            case = {**case, "text": got["text"]}
        cases.append(case)
    return {"about": "The checkpoint block reader and the context estimate, as every host must read them.",
            "contract": CONTRACT["version"], "parse": cases,
            "estimate": [{"characters": n, "tokens": reference.estimate(CONTRACT, n)} for n in ESTIMATE_CASES]}


def render(value):
    return json.dumps(value, indent=1, ensure_ascii=False) + "\n"


def main(argv):
    check = "--check" in argv
    problems = reference.contract_problems(CONTRACT)
    if problems:
        raise SystemExit("the contract is not valid:\n" + "\n".join(problems))
    wanted = {"turns.json": render({"about": "Normalized event streams and the decisions every checkpoint engine "
                                             "must give for them. Generated by make_fixtures.py; do not edit.",
                                    "contract": CONTRACT["version"],
                                    "turns": [build(item) for item in scenarios()]}),
              "support.json": render(support())}
    folder = HERE / "fixtures"
    stale = []
    for name, text in wanted.items():
        path = folder / name
        if check:
            if not path.exists() or path.read_text(encoding="utf-8") != text:
                stale.append(name)
        else:
            path.write_text(text, encoding="utf-8")
    extra = sorted(p.name for p in folder.glob("*.json") if p.name not in wanted)
    if check and (stale or extra):
        raise SystemExit(f"fixtures out of date: {stale + extra}; run python3 Specs/turn-events/make_fixtures.py")
    print(f"{len(scenarios())} turns, {len(PARSE_CASES)} parse cases, {len(ESTIMATE_CASES)} estimates"
          + (" are up to date" if check else " written"))


if __name__ == "__main__":
    main(sys.argv[1:])
