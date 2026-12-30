#!/usr/bin/env python3
"""Writes Verification/fixtures/traces/*.json: the seeded bugs as replayable sequences.

Each fixture holds the sequence as the bug produced it and the corrected sequence, at the
level of the spec's variables. They are reconstructions from the bug reports, written by
walking the spec (and, for the bug, its deliberately broken variant) along a scripted list of
actions. Nothing in them was captured from a device: no names, messages, tokens or paths.

    python3 Verification/fixtures/make_fixtures.py [--check]

--check exits 1 when a committed fixture differs from what this script writes.
"""

from __future__ import annotations

import json
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))

from specs import engine  # noqa: E402
from specs.backend_failover import BackendFailoverLifecycle  # noqa: E402
from specs.prompt_delivery import InputPromptDelivery  # noqa: E402
from specs.relay_identity import MCPRelayIdentity  # noqa: E402
from specs.sse_resync import SSEResyncReplay  # noqa: E402

PROVENANCE = ("Reconstructed from the bug report as a sequence of spec-level states. "
              "Not a capture: it holds no user content.")


def walk(spec, script, ghost=()):
    """Follows `script`, a list of (action label, predicate on the next state or None)."""
    state, steps = spec.init(), []
    for label, pick in script:
        options = [s for a, s in spec.next(state) if a == label and (pick is None or pick(s))]
        if not options:
            raise SystemExit(f"{spec.name}: {label} is not enabled at step {len(steps) + 1}")
        state = options[0]
        steps.append({"action": label, "state": engine.state_to_json(state, ghost)})
    return steps


def spec_fixture(fid, entry, title, make, constants, bug_script, fixed_script, ghost=()):
    spec = make()
    out = {"id": fid, "ledger_entry": entry, "title": title, "provenance": PROVENANCE,
           "spec": spec.name, "constants": constants, "init": engine.state_to_json(spec.init(), ghost)}
    if ghost:
        out["ghost"] = list(ghost)
    out["recorded_bug"] = {"steps": walk(make(broken=True), bug_script, ghost)}
    out["corrected"] = {"steps": walk(spec, fixed_script, ghost)}
    return out


def build() -> dict:
    files = {}

    files["silent_empty_turn.json"] = spec_fixture(
        "fixture-silent-empty-turn", "silent-empty-backend-turn",
        "A backend ends its turn with no text, tool call or output tokens",
        lambda **v: BackendFailoverLifecycle(3, **v), {"NumBackends": 3},
        bug_script=[("StartTurn", None), ("BackendFinishes", None)],
        fixed_script=[("StartTurn", None), ("BackendFinishes", None), ("EmitOutput", None), ("BackendFinishes", None)])

    files["stale_tab_catchup.json"] = spec_fixture(
        "fixture-stale-tab-catchup", "sse-catchup-loss-stale-tabs",
        "A tab reconnects after the in-memory ring dropped frames it never received",
        lambda **v: SSEResyncReplay(5, 2, 3, **v), {"MaxSeq": 5, "RingCap": 2, "MaxReplayGap": 3},
        bug_script=[("PublishDelta", None), ("ClientDisconnect", None), ("PublishDelta", None),
                    ("PublishDelta", None), ("PublishDelta", None), ("ClientReconnect", None)],
        fixed_script=[("PublishDelta", None), ("ClientDisconnect", None), ("PublishDelta", None),
                      ("PublishDelta", None), ("PublishDelta", None), ("ClientReconnect", None),
                      ("CompleteResyncSnapshot", lambda s: s["clientDelivered"] == (1, 2, 3, 4))])

    files["prompt_hidden_until_reopen.json"] = spec_fixture(
        "fixture-prompt-hidden-until-reopen", "prompt-hidden-until-reopen",
        "An agent's question reaches the open tab only as a pending-input count",
        lambda **v: InputPromptDelivery(3, **v), {"MaxEvents": 3},
        bug_script=[("HostRaisesPrompt(open_ended)", None), ("DeliverSSESessionsStatus", None),
                    ("ClientSwitchesAway", None), ("ClientOpensTab", None), ("CompleteTabDetailRefresh", None)],
        fixed_script=[("HostRaisesPrompt(open_ended)", None), ("DeliverSSESessionsStatus", None),
                      ("CompleteTabDetailRefresh", None)])

    def hello(state):
        return (state["lastCallerKind"], state["lastVerifiedTab"], state["lastStamp"], state["lastClaimedTab"],
                state["lastClaimedBack"]) == ("tab", "home", "Codex", "home", "Codex")

    tabs, backends = ("home", "project"), ("ClaudeCode", "Codex", "Copilot")
    files["relay_failover_home.json"] = spec_fixture(
        "fixture-relay-failover-home", "relay-spoofed-backend-home",
        "Home fails over to a second backend, which then connects to the MCP relay",
        lambda **v: MCPRelayIdentity(tabs, backends, **v), {"Tabs": list(tabs), "Backends": list(backends)},
        bug_script=[("HostLaunchesBackend(home,Codex)", None), ("AuthenticatePeer", hello)],
        fixed_script=[("HostLaunchesBackend(home,Codex)", None), ("AuthenticatePeer", hello)],
        ghost=("lastLegitimate",))

    files["individual_quota_phrase.json"] = {
        "id": "fixture-individual-quota-phrase", "ledger_entry": "individual-quota-phrase-failover",
        "title": "A backend reports its plan quota in words the fixed phrase list did not hold",
        "provenance": "The provider's error wording, with the reset time replaced by a fixed one.",
        "phrase": "Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 4h44m53s.",
        "reset_seconds": 4 * 3600 + 44 * 60 + 53,
    }

    gap = 8
    heights = [("row-1", 96), ("row-2", 212), ("row-3", 60)]

    def laid_out(slot_heights):
        rows, y = [], 0
        for (rid, content), slot in zip(heights, slot_heights):
            rows.append({"id": rid, "y": y, "content": content})
            y += slot + gap
        return rows

    files["transcript_row_frames.json"] = {
        "id": "fixture-transcript-row-frames", "ledger_entry": "ios-transcript-rows-overlap",
        "title": "A recycled transcript cell is laid out with the previous row's height",
        "provenance": "Synthetic frames in points: y is the row's top, content the height it draws. "
                      "No transcript text.",
        # row-2 reuses a cell that last measured 96 points, and draws 212.
        "recorded_bug": {"rows": laid_out([96, 96, 60])},
        "corrected": {"rows": laid_out([96, 212, 60])},
    }
    files["log_write_enospc.json"] = {
        "id": "fixture-log-write-enospc", "ledger_entry": "log-write-aborts-host",
        "title": "The disk fills while the host is writing its log",
        "provenance": "Reconstructed from the crash report: an append to the log failed with ENOSPC and "
                      "the process aborted on the exception. Outcomes only, no log lines.",
        "errno": 28,
        # One entry per log line: does the volume have room for it?
        "writes": ["ok", "fail", "fail", "fail", "ok"],
        "recorded_bug": {"outcomes": ["written", "aborted"], "process": "aborted"},
        "corrected": {"outcomes": ["written", "dropped", "dropped", "dropped", "written"], "process": "running",
                      "failure_reports": 1, "note_lines_dropped": 3},
    }
    files["engine_stale_launch_constraint.json"] = {
        "id": "fixture-engine-stale-launch-constraint", "ledger_entry": "engine-not-respawned-after-rebuild",
        "title": "The engine exits after its app was rebuilt in place, and launchd cannot spawn the new executable",
        "provenance": "Reconstructed from launchd's log of the incident: every respawn failed on the agent's "
                      "launch constraint, each kickstart was answered as a success and the agent stayed "
                      "'enabled', for 20 minutes, until it was booted out and registered again by hand. "
                      "Times and outcomes only.",
        "policy": {"confirm_within": 30, "repair_settles": 20},
        "scenario": {"spawn_fails_until_registered_again": True, "kickstart_reports_success": True,
                     "registered_status": "enabled", "engine_up_after_registering_s": 1},
        "observed_for_s": 1200,
        "recorded_bug": {"running_after_s": None, "repairs": []},
        "corrected": {"repairs": ["reregister"], "running_within_s": 50},
    }
    files["backend_contract_defects.json"] = {
        "id": "fixture-backend-contract",
        "title": "What the backend adapters gave on the contract's cases before their fixes",
        "provenance": "The contract suite's first runs on the unfixed adapters, 2026-12-23 and 24; reason.denied on "
                      "2026-12-30, with the adapter's check for a refused tool turned off. `outcome` holds only "
                      "the parts that were wrong; the wire is the synthetic one in Specs/turn-events/fixtures/backends.",
        "defects": [
            {"ledger_entry": entry, "backend": backend, "case": case, "outcome": outcome}
            for entry, backend, case, outcome in (
                ("claude-thinking-empty", "Claude Code", "thinking.streamed", {"thinking": ""}),
                ("copilot-failed-tool-without-reason", "Copilot", "tool.fails", {"tools": [
                    {"id": "call", "state": "running", "command": None, "output": None},
                    {"id": "call", "state": "failed", "command": None, "output": None}]}),
                ("codex-limit-without-lift-time", "Codex", "limits.reached",
                 {"limits": [{"code": "usageLimitExceeded", "lifts": False, "beforeEnd": True}]}),
                ("attached-image-note-not-recognised", "Codex", "images.attached", {"image": "path"}),
                ("attached-image-note-not-recognised", "Antigravity", "images.attached", {"image": "path"}),
                ("antigravity-exit-without-result-was-success", "Antigravity", "stop.cutShort",
                 {"ends": [{"kind": "done", "message": ""}]}),
                ("local-model-usage-missing", "Local Model", "usage.turn", {"usage": []}),
                ("local-model-paragraphs-run-together", "Local Model", "text.paragraphs",
                 {"text": "Running the check.The check ran."}),
                ("local-model-cut-stream-was-success", "Local Model", "stop.cutShort",
                 {"ends": [{"kind": "done", "message": ""}]}),
                ("local-model-error-without-reason", "Local Model", "error.refused",
                 {"ends": [{"kind": "failure", "message": "Server returned HTTP 404"}]}),
                # Before turns carried a reason: a used-up plan was a failure like any other.
                *(("turn-end-without-reason", backend, "reason.usageLimit", {"reasons": [
                    {"reason": "unknown", "code": None, "message": "You've hit your limit", "beforeEnd": True}]})
                  for backend in ("Claude Code", "Copilot", "Codex", "Antigravity")),
                ("turn-end-without-reason", "Local Model", "reason.timedOut", {"reasons": []}),
                # A tool call the CLI refused by itself, with no reply after it, was a finished turn.
                ("home-run-without-a-reply-succeeds", "Antigravity", "reason.denied", {"reasons": [
                    {"reason": "finished", "code": None, "message": "", "beforeEnd": True}]}),
            )],
    }
    return files


def main() -> int:
    target = HERE / "traces"
    files = build()
    check = "--check" in sys.argv[1:]
    stale = []
    for name, payload in files.items():
        text = json.dumps(payload, indent=1, sort_keys=True) + "\n"
        path = target / name
        if check:
            if not path.exists() or path.read_text() != text:
                stale.append(name)
        else:
            target.mkdir(parents=True, exist_ok=True)
            path.write_text(text)
    extra = sorted(p.name for p in target.glob("*.json") if p.name not in files) if target.exists() else []
    if check and (stale or extra):
        print("fixtures differ from make_fixtures.py: " + ", ".join(stale + extra))
        return 1
    print(f"{len(files)} fixtures {'match' if check else 'written to'} {target}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
