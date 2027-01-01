"""The obligations the gate evaluates from the suites' artifacts and the committed fixtures.

Every obligation carries a negative control: the same check run against a deliberately broken
spec, implementation or trace, which it must reject. An obligation whose control is not caught
does not count as passed.
"""

from __future__ import annotations

import json
import os
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Callable, Dict, List, Optional

VERIFICATION = Path(__file__).resolve().parent.parent
if str(VERIFICATION) not in sys.path:
    sys.path.insert(0, str(VERIFICATION))

from reference import (backend_contract, cluster_join, context_checkpoints, duo_sdk_settings, engine_recovery, familiar_approvals,  # noqa: E402
                       familiar_roundups, handoff_proved_later, host_command_caller, limit_phrases, model_scoped_limits, replay_window,
                       reply_checkpoints, space_publishing, turn_contract)
from specs import engine  # noqa: E402
from specs.backend_failover import BackendFailoverLifecycle  # noqa: E402
from specs.coordinator_lease import CoordinatorLease  # noqa: E402
from specs.prompt_delivery import InputPromptDelivery  # noqa: E402
from specs.relay_identity import MCPRelayIdentity  # noqa: E402
from specs.session_move import SessionMove  # noqa: E402
from specs.session_ownership import SessionOwnership  # noqa: E402
from specs.sse_remote_owner import SSERemoteOwner  # noqa: E402
from specs.sse_resync import SSEResyncReplay  # noqa: E402
from specs.standby_promotion import StandbyPromotion  # noqa: E402
from specs.steering_note_delivery import SteeringNoteDelivery  # noqa: E402

from . import checks, lists  # noqa: E402
from .model import Control, Result  # noqa: E402

FIXTURES = VERIFICATION / "fixtures"

# spec name -> factory(constants, **variant)
SPECS: Dict[str, Callable] = {
    "BackendFailoverLifecycle": lambda c, **v: BackendFailoverLifecycle(c.get("NumBackends", 3), **v),
    "SSEResyncReplay": lambda c, **v: SSEResyncReplay(c.get("MaxSeq", 5), c.get("RingCap", 2), c.get("MaxReplayGap", 3), **v),
    "InputPromptDelivery": lambda c, **v: InputPromptDelivery(c.get("MaxEvents", 3), **v),
    "MCPRelayIdentity": lambda c, **v: MCPRelayIdentity(c.get("Tabs", ("home", "project")),
                                                        c.get("Backends", ("ClaudeCode", "Codex", "Copilot")), **v),
    "SessionMove": lambda c, **v: SessionMove(c.get("MaxEpoch", 7), **v),
    "SteeringNoteDelivery": lambda c, **v: SteeringNoteDelivery(c.get("Notes", ("n1", "n2")), **v),
    "SessionOwnership": lambda c, **v: SessionOwnership(c.get("MaxEpoch", 4), c.get("MaxStep", 3), **v),
    "SSERemoteOwner": lambda c, **v: SSERemoteOwner(c.get("MaxEvents", 4), c.get("MaxOwners", 3), c.get("RingCap", 2),
                                                    c.get("MaxReplayGap", 3), c.get("Leap", 6), c.get("Lag", 1), **v),
    "CoordinatorLease": lambda c, **v: CoordinatorLease(c.get("Devices", ("a", "b", "c")), c.get("Jobs", ("j",)),
                                                        c.get("MaxEpoch", 3), c.get("MaxRenew", 0), **v),
    "StandbyPromotion": lambda c, **v: StandbyPromotion(c.get("MaxEpoch", 4), c.get("Writes", (1, 2, 3)), **v),
}
BROKEN_INVARIANT = {
    "BackendFailoverLifecycle": "NoSilentEmptySuccess",
    "SSEResyncReplay": "NoLostOrDuplicatedEvents",
    "InputPromptDelivery": "PendingPromptVisibleOrRefreshArmed",
    "MCPRelayIdentity": "EveryLegitimateSpawnAccepted",
    "SessionMove": "OnlyTheOwnerWorks",
    "SteeringNoteDelivery": "NoNoteLost",
    "SessionOwnership": "NoStaleAppend",
    "SSERemoteOwner": "LiveClientHasTheTab",
    "CoordinatorLease": "OneCoordinatorPerEpoch",
    "StandbyPromotion": "NoSilentLoss",
}
FOLDED_SPECS = ("DuplexVoiceLifecycle", "ChildTabMergeRollout")


# --- MODEL CHECKED ----------------------------------------------------------------------------

def model_checked(tlc: Optional[dict]) -> List[Result]:
    summary = ((tlc or {}).get("artifacts") or {}).get("summary") or {}
    specs = {s["spec"]: s for s in summary.get("specs", [])}
    controls = {c["spec"]: c for c in summary.get("negativeControls", [])}
    results = []
    for name in list(SPECS) + list(FOLDED_SPECS):
        checked = specs.get(name)
        passed = bool(checked) and checked.get("invariantViolations") == 0 and checked.get("distinctStates", 0) > 0
        detail = (f"TLC: {checked['distinctStates']} distinct states, {checked['statesGenerated']} generated, "
                  f"depth {checked['searchDepth']}, 0 invariant violations") if checked else "TLC did not report this spec"
        control = None
        if name in SPECS:
            caught = controls.get(f"{name}Broken")
            control = Control(
                f"Specs/tla/broken/{name}Broken.tla", bool(caught and caught.get("counterexampleFound")),
                (f"TLC counterexample of {caught['counterexampleStates']} states violating "
                 f"{caught['violatedInvariant']}") if caught else "TLC reported no counterexample")
        results.append(Result(f"tlc-{name}", "MODEL CHECKED", passed, detail, control, suite="tlc"))
    for name, make in SPECS.items():
        explored = engine.explore(make({}))
        tlc_states = specs.get(name, {}).get("distinctStates")
        passed = explored["violation"] is None and tlc_states == explored["distinct"]
        detail = (f"executable form explores {explored['distinct']} distinct states with no violation; "
                  f"TLC reports {tlc_states}")
        broken = engine.explore(make({}, broken=True))
        control = Control(
            "executable form of the broken variant", broken["violation"] == BROKEN_INVARIANT[name],
            f"violates {broken['violation']} after {len(broken['trace'])} states" if broken["violation"]
            else "no violation found")
        results.append(Result(f"exec-spec-{name}", "MODEL CHECKED", passed, detail, control, suite="tlc"))
    return results


# --- TRACE CONFORMANCE ------------------------------------------------------------------------

def inject_forbidden_step(trace: dict) -> Optional[dict]:
    """A copy of a conforming trace cut at the first state where the broken variant of the spec
    can take a step the real spec forbids, with that step appended. None when no state of the
    trace offers one."""
    name, constants = trace["spec"], trace.get("constants", {})
    spec, broken = SPECS[name](constants), SPECS[name](constants, broken=True)
    ghost = set(trace.get("ghost", []))

    def seen(state):
        return engine.freeze({k: v for k, v in state.items() if k not in ghost})

    current = spec.init()
    states = [current]
    for step in trace["steps"]:
        post = engine.canonical_state(step["state"])
        match = [s for _, s in spec.next(current) if seen(s) == seen(post)]
        if seen(post) != seen(current) and match:
            current = match[0]
        states.append(current)
    for index, state in enumerate(states):
        allowed = {seen(s) for _, s in spec.next(state)} | {seen(state)}
        for label, bad in broken.next(state):
            if seen(bad) not in allowed:
                return dict(trace, steps=trace["steps"][:index] + [{
                    "action": label, "injected": True, "state": engine.state_to_json(bad, ghost)}])
    return None


def check_traces(traces: List[dict]) -> Dict:
    steps, actions = 0, set()
    for trace in traces:
        spec = SPECS[trace["spec"]](trace.get("constants", {}))
        failure = engine.check_trace(spec, trace)
        if failure:
            return {"ok": False, "failure": dict(failure, seed=trace.get("seed"))}
        steps += len(trace["steps"])
        actions |= {s["action"].split("(")[0] for s in trace["steps"]}
    return {"ok": True, "steps": steps, "actions": sorted(actions)}


TRACE_OBLIGATIONS = [
    ("trace-failover-kernel", "failover_traces.json", "BackendFailoverLifecycle",
     "classifier, BackendLimitTracker, BackendFallback.next and ChatSession.emptyTurnFailure"),
    ("trace-sse-broker", "sse_traces.json", "SSEResyncReplay", "RemoteSSEBroker ring and catch-up decisions"),
    ("trace-prompt-host", "prompt_traces.json", "InputPromptDelivery", "ChatSession input requests"),
    ("trace-relay-registry", "relay_traces.json", "MCPRelayIdentity",
     "WorkspaceSandboxRuntimeRegistry and MCPRelay.authenticatePeer"),
    ("trace-cluster-lease", "lease_traces.json", "CoordinatorLease",
     "CoordinatorSeat, KernelStore and StoreCommitter under random faults"),
    ("trace-cluster-standby", "standby_traces.json", "StandbyPromotion",
     "ClusterKernel copies, promotions, step-downs and leader claims of a pair"),
    ("trace-cluster-recovery", "recovery_traces.json", "SessionOwnership",
     "ClusterRelay routes, TabShips, OutsideActions records and ClusterKernel.recoverSession while devices are lost"),
]


def trace_conformance(swift: Optional[dict]) -> List[Result]:
    artifacts = (swift or {}).get("artifacts") or {}
    results = []
    for oid, file, spec_name, what in TRACE_OBLIGATIONS:
        traces = (artifacts.get(file) or {}).get("traces") or []
        if not traces:
            results.append(Result(oid, "TRACE CONFORMANCE", False, f"no recording {file} from the Swift suite",
                                  Control("injected out-of-spec step", False, "nothing to inject into"),
                                  suite="swift-host"))
            continue
        verdict = check_traces(traces)
        if verdict["ok"]:
            detail = (f"{len(traces)} recorded traces, {verdict['steps']} steps of real {what}: every step is a "
                      f"{spec_name} transition ({', '.join(verdict['actions'])})")
            counterexample = ""
        else:
            failure = verdict["failure"]
            detail = (f"seed {failure['seed']} step {failure['step']} ({failure['action']}): {failure['reason']}")
            counterexample = json.dumps(failure, sort_keys=True)
        control = Control("an out-of-spec step injected into a recorded trace", False, "no state offers a forbidden step")
        for trace in traces:
            mutated = inject_forbidden_step(trace)
            if mutated is None:
                continue
            rejected = engine.check_trace(SPECS[spec_name](trace.get("constants", {})), mutated)
            at = len(mutated["steps"])
            caught = bool(rejected) and rejected["step"] == at
            control = Control(
                f"{mutated['steps'][-1]['action']} from the broken variant injected at step {at} of seed {trace.get('seed')}",
                caught, f"rejected: {rejected['reason']}" if rejected else "the checker accepted the injected step")
            break
        results.append(Result(oid, "TRACE CONFORMANCE", verdict["ok"], detail, control, counterexample, "swift-host"))
    return results


# --- DIFFERENTIAL -----------------------------------------------------------------------------

COARSE = {"modelUnavailable": "failover", "providerOutage": "failover"}


def limit_mismatches(rows: List[dict], limit_rule=limit_phrases.is_limit_error) -> List[dict]:
    out = []
    for row in rows:
        want = limit_phrases.expected_row(row["text"])
        got = (COARSE.get(row["kind"], row["kind"]), row["isLimit"], row.get("resetSeconds"))
        if got != (want["class"], want["isLimit"], want["resetSeconds"]):
            out.append({"text": row["text"], "implementation": got,
                        "reference": (want["class"], want["isLimit"], want["resetSeconds"])})
    return out


def window_mismatches(cases: List[dict]) -> List[dict]:
    out = []
    for case in cases:
        want = replay_window.select(case["published"], case["ringCap"], case["maxGap"], case["cursor"],
                                    case.get("frameBudget"))
        got = {k: case[k] for k in ("kind", "frames", "reason", "latest") if k in case}
        if got != want:
            out.append({"case": {k: case[k] for k in ("published", "ringCap", "maxGap", "cursor") if k in case},
                        "implementation": got, "reference": want})
    return out


def relay_mismatches(rows: List[dict], spec: MCPRelayIdentity) -> List[dict]:
    out = []
    for row in rows:
        authorized = ({row["configured"]} | set(row["launched"])) if row["kind"] == "tab" else set()
        outcome, tab, backends = spec.decide(row["configured"], authorized, row["kind"], row["verifiedTab"],
                                             row["stamp"], row["claimedTab"], row["claimedBackend"])
        if (row["outcome"], row["acceptedTab"]) != (outcome, tab) or row["acceptedBackend"] not in backends:
            out.append({"hello": row, "spec": [outcome, tab, sorted(backends)]})
    return out


def engine_decision_mismatches(rows: List[dict], rule=engine_recovery.next_action) -> List[dict]:
    out = []
    for row in rows:
        want = rule(row["hostRunning"], row["elapsed"], row["repairsTried"], row["sinceLastRepair"], row["repairs"])
        if row["action"] != want:
            out.append({"case": {k: row[k] for k in ("hostRunning", "elapsed", "repairsTried", "sinceLastRepair", "repairs")},
                        "implementation": row["action"], "reference": want})
    return out


def model_scope_mismatches(data: dict, rule=model_scoped_limits.scope_rule,
                           lifts=model_scoped_limits.read_lifts) -> List[dict]:
    out = []
    for row in data.get("rows") or []:
        want = model_scoped_limits.expected_blocked(row, rule)
        if row["blocked"] != want:
            out.append({"refusal": {k: row[k] for k in ("backend", "model", "message", "window")},
                        "implementation": row["blocked"], "reference": want})
        if "next" in row and row["next"] != model_scoped_limits.expected_next(row, rule):
            out.append({"refusal": {k: row[k] for k in ("backend", "model", "message", "window")},
                        "implementation": row["next"], "reference": model_scoped_limits.expected_next(row, rule)})
    for read in data.get("reads") or []:
        if read["lifted"] != lifts(read["refused"], read["room"]):
            out.append({"read": read, "reference": lifts(read["refused"], read["room"])})
    return out


def differential(swift: Optional[dict]) -> List[Result]:
    artifacts = (swift or {}).get("artifacts") or {}
    results = []

    rows = (artifacts.get("limit_classification.json") or {}).get("rows") or []
    bad = limit_mismatches(rows)
    # The broken implementation: the fixed phrase list alone, as shipped before db1a0ecf.
    broken_rows = [dict(text=r["text"], kind=limit_phrases.classify(r["text"], limit_phrases.is_limit_error_before_quota_fix),
                        isLimit=limit_phrases.is_limit_error_before_quota_fix(r["text"]),
                        **({"resetSeconds": r["resetSeconds"]} if "resetSeconds" in r else {})) for r in rows]
    caught = limit_mismatches(broken_rows)
    results.append(Result(
        "diff-limit-classification", "DIFFERENTIAL", bool(rows) and not bad,
        f"{len(rows)} phrases: BackendFailoverClassifier, UsageLimit.isLimitError and reset times agree with the reference"
        if rows and not bad else (f"{len(bad)} of {len(rows)} phrases disagree" if rows else "no recording"),
        Control("the pre-fix phrase list (no quota-wording rule) in place of the real classifier", bool(caught),
                f"{len(caught)} phrases disagree with the reference, first: {caught[0]['text']!r}" if caught else "no disagreement"),
        json.dumps(bad[0], sort_keys=True) if bad else "", "swift-host"))

    scoped = artifacts.get("model_scoped_limits.json") or {}
    count = len(scoped.get("rows") or []) + len(scoped.get("reads") or [])
    bad = model_scope_mismatches(scoped)
    caught = model_scope_mismatches(scoped, model_scoped_limits.whole_backend_rule, model_scoped_limits.read_lifts_before_fix)
    results.append(Result(
        "diff-model-scoped-limits", "DIFFERENTIAL", bool(count) and not bad,
        f"{count} refusals and reads: BackendLimitTracker's model scopes, BackendFallback's pick and read lifts match the reference"
        if count and not bad else (f"{len(bad)} of {count} cases disagree" if count else "no recording"),
        Control("the pre-fix rules (every refusal limits the whole backend; a reading's limit lifts at any room)", bool(caught),
                f"{len(caught)} cases disagree, first: {json.dumps(caught[0], sort_keys=True)}" if caught else "no disagreement"),
        json.dumps(bad[0], sort_keys=True) if bad else "", "swift-host"))

    cases = (artifacts.get("replay_window.json") or {}).get("cases") or []
    bad = window_mismatches(cases)
    broken_cases = []
    for case in cases:
        got = replay_window.select_ring_tail_bug(case["published"], case["ringCap"], case["maxGap"], case["cursor"])
        broken_cases.append(dict({k: v for k, v in case.items() if k not in ("kind", "frames", "reason", "latest")}, **got))
    caught = window_mismatches(broken_cases)
    results.append(Result(
        "diff-replay-window", "DIFFERENTIAL", bool(cases) and not bad,
        f"{len(cases)} reconnects (ring size, gap limit, budget, every cursor): RemoteSSEBroker's catch-up matches the reference"
        if cases and not bad else (f"{len(bad)} of {len(cases)} reconnects disagree" if cases else "no recording"),
        Control("a broker that replays the ring's tail even when frames before it are gone", bool(caught),
                f"{len(caught)} reconnects disagree, first: {json.dumps(caught[0]['case'], sort_keys=True)}" if caught else "no disagreement"),
        json.dumps(bad[0], sort_keys=True) if bad else "", "swift-host"))

    decisions = artifacts.get("relay_decisions.json") or {}
    rows = decisions.get("rows") or []
    bad = relay_mismatches(rows, MCPRelayIdentity())
    caught = relay_mismatches(rows, MCPRelayIdentity(broken=True))
    results.append(Result(
        "diff-relay-decisions", "DIFFERENTIAL", bool(rows) and not bad,
        f"{len(rows)} hellos (every registry state and caller in the model): MCPRelay.authenticatePeer decides as the spec does"
        if rows and not bad else (f"{len(bad)} of {len(rows)} decisions disagree" if rows else "no recording"),
        Control("the pre-fix rule (only the tab's configured backend is accepted) in place of the spec", bool(caught),
                f"{len(caught)} real decisions disagree with it" if caught else "no disagreement"),
        json.dumps(bad[0], sort_keys=True) if bad else "", "swift-host"))

    engine_rows = (artifacts.get("engine_recovery.json") or {}).get("decisions") or []
    bad = engine_decision_mismatches(engine_rows)
    # The broken implementation: the watcher that trusted the supervisor and never repaired anything.
    broken_rows = [dict(r, action=engine_recovery.next_action_before_fix(
        r["hostRunning"], r["elapsed"], r["repairsTried"], r["sinceLastRepair"], r["repairs"])) for r in engine_rows]
    caught = engine_decision_mismatches(broken_rows)
    results.append(Result(
        "diff-engine-recovery-decisions", "DIFFERENTIAL", bool(engine_rows) and not bad,
        f"{len(engine_rows)} decisions (host up or down, time since the exit, repairs tried and available): "
        f"EngineRecovery.nextAction decides as the reference does"
        if engine_rows and not bad else (f"{len(bad)} of {len(engine_rows)} decisions disagree" if engine_rows else "no recording"),
        Control("a watcher that only waits for the supervisor, in place of the real decisions", bool(caught),
                f"{len(caught)} decisions disagree with the reference, first: {json.dumps(caught[0]['case'], sort_keys=True)}"
                if caught else "no disagreement"),
        json.dumps(bad[0], sort_keys=True) if bad else "", "swift-host"))

    roundup_rows = (artifacts.get("familiar_roundups.json") or {}).get("rows") or []
    bad = familiar_roundups.mismatches(roundup_rows)
    caught = familiar_roundups.mismatches(roundup_rows, hold_for_round_ups=False)
    notified = sum(1 for r in roundup_rows if r["result"].get("outcome") == "notify" or r["result"].get("pushed"))
    results.append(Result(
        "diff-familiar-roundup-decisions", "DIFFERENTIAL", bool(roundup_rows) and not bad,
        f"{len(roundup_rows)} notes and ticks over 3 days ({notified} notifications): HomeSuggestions' budget and "
        f"FamiliarRoundUps decide as the reference does (3 a day, none 22-8, held notes in the 8 AM round-up)"
        if roundup_rows and not bad else (f"{len(bad)} of {len(roundup_rows)} decisions disagree" if roundup_rows else "no recording"),
        Control("the behaviour before round-ups (notes that can't notify are never delivered)", bool(caught),
                f"{len(caught)} decisions disagree with the reference, first: {json.dumps(caught[0]['event'], sort_keys=True)}"
                if caught else "no disagreement"),
        json.dumps(bad[0], sort_keys=True) if bad else "", "swift-host"))

    harmless = (artifacts.get("harmless_commands.json") or {}).get("rows") or []
    spending = (artifacts.get("spending_commands.json") or {}).get("rows") or []
    bad = [r for r in harmless + spending if r["asks"] != r["spends"]]
    # Before: the word anywhere in the command was enough to ask.
    words = re.compile(r"\b(pay|purchase|checkout|transfer|stripe|venmo|paypal)\b", re.I)
    caught = [r for r in harmless + spending if bool(words.search(r["command"])) != r["spends"]]
    complete = bool(harmless) and bool(spending)
    results.append(Result(
        "diff-spending-guardrail-decisions", "DIFFERENTIAL", complete and not bad,
        f"{len(harmless)} commands that only mention a payment word don't ask and {len(spending)} that can spend, or "
        f"can't be read, do: the real compiled policy decides each as labelled"
        if complete and not bad else (f"{len(bad)} decisions differ from their label" if complete else "no recording"),
        Control("the rule before (a payment word anywhere in the command asks)", bool(caught),
                f"{len(caught)} harmless commands would ask" if caught else "no disagreement"),
        json.dumps(bad[0], sort_keys=True) if bad else "", "swift-host"))

    reads = (artifacts.get("message_reads.json") or {}).get("rows") or []
    sends = (artifacts.get("message_sends.json") or {}).get("rows") or []
    bad = [r for r in reads + sends if r["asks"] != r["sends"]]
    # Before: an app's name with a word like `return` after it, or a program called mail, was enough to ask.
    named = re.compile(r"osascript\b.*\b(messages|mail|messenger|whatsapp|discord|slack|telegram)\b.*"
                       r"\b(send|keystroke|click|return)\b|(^|/)mail( |$)", re.I)
    caught = [r for r in reads if named.search(r["command"])]
    # Before: the rule read one line at a time, so a send over several lines never asked.
    unseen = [r for r in sends if "osascript" in r["command"] and "\n" in r["command"] and not named.search(r["command"])]
    complete = bool(reads) and bool(sends)
    results.append(Result(
        "diff-message-rule-decisions", "DIFFERENTIAL", complete and not bad,
        f"{len(reads)} commands that only read from a messaging app or run another program called Mail don't ask and "
        f"{len(sends)} that send, or can't be read, do: the real gate decides each as labelled, with a rule saved by an older host"
        if complete and not bad else (f"{len(bad)} decisions differ from their label" if complete else "no recording"),
        Control("the rule before (the app's name and the word return, or a program called mail, ask; one line at a time)",
                bool(caught) and bool(unseen),
                f"{len(caught)} commands that only read would ask and {len(unseen)} sends over several lines wouldn't"
                if caught and unseen else "no disagreement"),
        json.dumps(bad[0], sort_keys=True) if bad else "", "swift-host"))

    harmless = (artifacts.get("firewall_exit_status.json") or {}).get("rows") or []
    reaching = (artifacts.get("firewall_exit_status_blocked.json") or {}).get("rows") or []
    bad = [r for r in harmless + reaching if r["denied"] != r["reaches"]]
    # Before: the `?` of an unquoted `$?` was a wildcard after an unknown variable, which refuses the command.
    refused = [r for r in harmless if "$?" in r["command"]]
    # Reading `$?` as plain text instead would let a path be finished with it.
    finished = [r for r in reaching if re.search(r"app\$\?", r["command"])]
    complete = bool(harmless) and bool(reaching)
    results.append(Result(
        "diff-firewall-exit-status", "DIFFERENTIAL", complete and not bad,
        f"{len(harmless)} commands with an exit status that reach no other project run and {len(reaching)} that could reach "
        f"one, or can't be read, are refused: the real gate decides each as labelled for a personal agent"
        if complete and not bad else (f"{len(bad)} decisions differ from their label" if complete else "no recording"),
        Control("the rule before (an unquoted $? is an unknown path), and one that ignores $?", bool(refused) and bool(finished),
                f"{len(refused)} harmless commands would be refused, and {len(finished)} paths finished with a status would run"
                if refused and finished else "no disagreement"),
        json.dumps(bad[0], sort_keys=True) if bad else "", "swift-host"))

    pushes = (artifacts.get("push_scans.json") or {}).get("rows") or []
    bad = [r for r in pushes if r["asks"] != (r["kind"] != "clean")]
    # Before: only the names in the push were looked up, and a branch the same line makes isn't there yet.
    asked = [r for r in pushes if r["kind"] == "clean" and not r["named"]]
    missed = [r for r in pushes if r["kind"] == "found" and r["named"]]
    complete = {r["kind"] for r in pushes} == {"clean", "found", "unread"}
    results.append(Result(
        "diff-new-branch-push-scans", "DIFFERENTIAL", complete and not bad,
        f"{len(pushes)} first pushes of a branch in real repositories: the real gate lets the ones with clean commits run and "
        f"asks for the ones with a private detail and the ones it can't read"
        if complete and not bad else (f"{len(bad)} decisions differ from their label" if complete else "no recording"),
        Control("the scan before (only the names in the push)", bool(asked) and bool(missed),
                f"{len(asked)} clean pushes would ask and {len(missed)} with a private detail would run"
                if asked and missed else "no disagreement"),
        json.dumps(bad[0], sort_keys=True) if bad else "", "swift-host"))

    approval_rows = (artifacts.get("familiar_approvals.json") or {}).get("rows") or []
    bad = familiar_approvals.mismatches(approval_rows)
    caught = familiar_approvals.mismatches(approval_rows, honor_edits=False)
    edits = sum(1 for r in approval_rows if r["event"].get("edit") is not None)
    results.append(Result(
        "diff-familiar-approval-decisions", "DIFFERENTIAL", bool(approval_rows) and not bad,
        f"{len(approval_rows)} decisions ({edits} edited approvals, a dismiss, the Scout's scope): the real "
        f"HomeSuggestions approves the user's edited prompt only for ask/createSpace, keeps a dismissed topic out "
        f"for a week, and lets the Scout suggest anything with work only after approval"
        if approval_rows and not bad else (f"{len(bad)} of {len(approval_rows)} decisions disagree" if approval_rows else "no recording"),
        Control("the behaviour before Edit (the suggested prompt runs whatever the user changed)", bool(caught),
                f"{len(caught)} decisions disagree with the reference, first: {json.dumps(caught[0]['event'], sort_keys=True)}"
                if caught else "no disagreement"),
        json.dumps(bad[0], sort_keys=True) if bad else "", "swift-host"))
    privacy_rows = [r for r in approval_rows if r["event"].get("kind") == "privacy"]
    bad = familiar_approvals.mismatches(privacy_rows)
    caught = familiar_approvals.mismatches(privacy_rows, fail_closed=False)
    results.append(Result(
        "diff-familiar-suggestion-private-by-default", "DIFFERENTIAL", bool(privacy_rows) and not bad,
        f"{len(privacy_rows)} proposals: the real HomeSuggestions keeps finance and message cards private whatever "
        f"the Scout says, and treats a card without the flag as private, as the reference does"
        if privacy_rows and not bad else (f"{len(bad)} of {len(privacy_rows)} decisions disagree" if privacy_rows else "no recording"),
        Control("the behaviour before private-by-default (only the Scout's flag counts)", bool(caught),
                f"{len(caught)} decisions disagree with the reference" if caught else "no disagreement"),
        json.dumps(bad[0], sort_keys=True) if bad else "", "swift-host"))
    request_rows = [r for r in approval_rows if r["event"].get("kind") == "request"]
    bad = familiar_approvals.mismatches(request_rows)
    caught = familiar_approvals.mismatches(request_rows, keep_whole=False)
    results.append(Result(
        "diff-familiar-suggestion-request-whole", "DIFFERENTIAL", bool(request_rows) and not bad,
        f"{len(request_rows)} suggested requests of 1,200 to 6,001 characters: the real HomeSuggestions approves "
        f"each whole with its ending, or refuses it unsaved over 6,000, as the reference does"
        if request_rows and not bad else (f"{len(bad)} of {len(request_rows)} decisions disagree" if request_rows else "no recording"),
        Control("the behaviour before (a suggested request was cut at 1,200 characters)", bool(caught),
                f"{len(caught)} decisions disagree with the reference, first: {json.dumps(caught[0]['event'], sort_keys=True)}"
                if caught else "no disagreement"),
        json.dumps(bad[0], sort_keys=True) if bad else "", "swift-host"))
    again_rows = [r for r in approval_rows if r["event"].get("kind") == "again"]
    bad = familiar_approvals.mismatches(again_rows)
    caught = familiar_approvals.mismatches(again_rows, refuse_handled=False)
    results.append(Result(
        "diff-familiar-reapproval-refused", "DIFFERENTIAL", bool(again_rows) and not bad,
        f"{len(again_rows)} repeat approvals (after Approve, after Dismiss): the real HomeSuggestions refuses both "
        f"with 409, so a card's work can't start twice"
        if again_rows and not bad else (f"{len(bad)} of {len(again_rows)} decisions disagree" if again_rows else "no recording"),
        Control("the behaviour before the status check (any card could be approved again)", bool(caught),
                f"{len(caught)} decisions disagree with the reference" if caught else "no disagreement"),
        json.dumps(bad[0], sort_keys=True) if bad else "", "swift-host"))

    space_rows = (artifacts.get("space_publishing.json") or {}).get("rows") or []
    space_bad = space_publishing.mismatches(space_rows)
    space_kinds = [
        ("diff-space-publishing-needs-permission", "only the tab the owner allowed publishes, and a refusal changes nothing",
         {"check_permission": False}, "any open tab may publish"),
        ("diff-space-publishing-tab-is-not-home", "an allowed tab can't delete, pin, unpin or give away a Space",
         {"like_home": True}, "an allowed tab may do all that Home's block can"),
        ("diff-space-publishing-confined", "an allowed tab's page comes only from inside the spaces folder (no outside "
         "path, traversal or link)", {"confine": False}, "`bundlePath` is read from wherever it leads"),
    ]
    for ident, claim, variant, broken in space_kinds:
        caught = space_publishing.mismatches(space_rows, **variant)
        results.append(Result(
            ident, "DIFFERENTIAL", bool(space_rows) and not space_bad,
            f"{len(space_rows)} publishes (6 callers, 15 kinds) through the real host: {claim}, as the reference decides"
            if space_rows and not space_bad else (f"{len(space_bad)} of {len(space_rows)} decisions disagree" if space_rows else "no recording"),
            Control(broken, bool(caught),
                    f"{len(caught)} decisions disagree with the reference, first: {json.dumps(caught[0]['event'], sort_keys=True)}"
                    if caught else "no disagreement"),
            json.dumps(space_bad[0], sort_keys=True) if space_bad else "", "swift-host"))

    caller_rows = (artifacts.get("host_command_caller.json") or {}).get("rows") or []
    caller_bad = host_command_caller.mismatches(caller_rows)
    caught = host_command_caller.mismatches(caller_rows, know_host_commands=False)
    results.append(Result(
        "diff-host-command-caller", "DIFFERENTIAL", bool(caller_rows) and not caller_bad,
        f"{len(caller_rows)} process trees through the real caller check: an ID below a command the host runs for "
        "itself never passes for a tab, and otherwise the ID closest to the host decides, as in the reference"
        if caller_rows and not caller_bad else (f"{len(caller_bad)} of {len(caller_rows)} decisions disagree" if caller_rows else "no recording"),
        Control("the host's own commands aren't known", bool(caught),
                f"{len(caught)} decisions disagree with the reference, first: {json.dumps(caught[0]['event'], sort_keys=True)}"
                if caught else "no disagreement"),
        json.dumps(caller_bad[0], sort_keys=True) if caller_bad else "", "swift-host"))

    join_rows = (artifacts.get("cluster_join.json") or {}).get("rows") or []
    bad = cluster_join.mismatches(join_rows)
    caught = cluster_join.mismatches(join_rows, member_founds=True)
    results.append(Result(
        "diff-cluster-join-one-cluster", "DIFFERENTIAL", bool(join_rows) and not bad,
        f"{len(join_rows)} joins (a device in no cluster, a member, a coordinator): the real host founds a cluster only when it is in none"
        if join_rows and not bad else (f"{len(bad)} of {len(join_rows)} joins disagree" if join_rows else "no recording"),
        Control("the host before the fix, where a member asked to let a device join founded a second cluster", bool(caught),
                f"{len(caught)} joins disagree with it" if caught else "no disagreement"),
        json.dumps(bad[0], sort_keys=True) if bad else "", "swift-host"))

    later_rows = (artifacts.get("handoff_proved_later.json") or {}).get("rows") or []

    def later_kind(kind):
        return [r for r in later_rows if r["event"].get("kind") == kind]

    standing_rows = later_kind("standing")
    bad = handoff_proved_later.mismatches(standing_rows)
    caught = handoff_proved_later.mismatches(standing_rows, split=False)
    waiting = sum(1 for r in standing_rows if r["result"].get("standing") == "waiting")
    results.append(Result(
        "diff-handoff-standing-splits-waiting-from-failed", "DIFFERENTIAL", bool(standing_rows) and not bad,
        f"{len(standing_rows)} handoffs (every done-now state, waiting reason and set of later proofs; {waiting} waiting): "
        f"CantripHomeProvedLater counts and labels them as the reference does, and first-try acceptance only counts "
        f"done-now verdicts"
        if standing_rows and not bad else (f"{len(bad)} of {len(standing_rows)} disagree" if standing_rows else "no recording"),
        Control("the behaviour before the split (an open later proof reads as not met and counts as a failure)",
                bool(caught), f"{len(caught)} real results disagree with it, first: "
                f"{json.dumps(caught[0]['event'], sort_keys=True)}" if caught else "no disagreement"),
        json.dumps(bad[0], sort_keys=True) if bad else "", "swift-host"))
    check_rows = later_kind("laterCheck")
    bad = handoff_proved_later.mismatches(check_rows)
    caught = handoff_proved_later.mismatches(check_rows, missing_is_failure=True)
    results.append(Result(
        "diff-handoff-later-check-decisions", "DIFFERENTIAL", bool(check_rows) and not bad,
        f"{len(check_rows)} verdicts: one later check turns its item to met only when confirmed, to failed only on an "
        f"observed failure with its quote, and otherwise leaves it waiting, as the reference does"
        if check_rows and not bad else (f"{len(bad)} of {len(check_rows)} disagree" if check_rows else "no recording"),
        Control("grading a later proof like a done-now criterion (missing proof is a miss)", bool(caught),
                f"{len(caught)} real decisions disagree with it" if caught else "no disagreement"),
        json.dumps(bad[0], sort_keys=True) if bad else "", "swift-host"))
    turn_rows = later_kind("turnEnd")
    bad = handoff_proved_later.mismatches(turn_rows)
    caught = handoff_proved_later.mismatches(turn_rows, later_in_criteria=True)
    results.append(Result(
        "diff-handoff-turn-end-grades-done-when-only", "DIFFERENTIAL", bool(turn_rows) and not bad,
        f"{len(turn_rows)} composed briefs: the turn-end check's criteria are doneWhen alone, the later proofs are named "
        f"to the checker as not part of it and listed for the tab"
        if turn_rows and not bad else (f"{len(bad)} of {len(turn_rows)} disagree" if turn_rows else "no recording"),
        Control("a brief that puts the later proofs on the finish line", bool(caught),
                f"{len(caught)} real briefs disagree with it" if caught else "no disagreement"),
        json.dumps(bad[0], sort_keys=True) if bad else "", "swift-host"))

    checkpoints = artifacts.get("context_checkpoints.json") or {}
    checkpoint_rows = checkpoints.get("decisions") or []
    bad = context_checkpoints.decision_mismatches(checkpoint_rows)
    caught = context_checkpoints.decision_mismatches(checkpoint_rows, context_checkpoints.due_by_backstops_only)
    results.append(Result(
        "diff-context-checkpoint-decisions", "DIFFERENTIAL", bool(checkpoint_rows) and not bad,
        f"{len(checkpoint_rows)} segments (tool calls, context, input tokens and wall time under three policies): "
        f"ContextCheckpointPolicy.due decides as the reference does"
        if checkpoint_rows and not bad
        else (f"{len(bad)} of {len(checkpoint_rows)} decisions disagree" if checkpoint_rows else "no recording"),
        Control("the rule without its context ceiling (tool calls, input tokens and wall time alone)", bool(caught),
                f"{len(caught)} real decisions disagree with it" if caught else "no disagreement"),
        json.dumps(bad[0], sort_keys=True) if bad else "", "swift-host"))
    turn = checkpoints.get("turn") or {}
    bad_turn = context_checkpoints.turn_violations(turn) if turn else []
    guards = context_checkpoints.guard_violations(checkpoints) if turn else []
    caught_turn = context_checkpoints.turn_violations(context_checkpoints.on_one_context(turn)) if turn else []
    results.append(Result(
        "diff-context-checkpoint-long-turn", "DIFFERENTIAL", bool(turn) and not bad_turn and not guards,
        (f"the real ChatSession's {turn.get('toolCalls')}-step turn ran as {turn.get('sessions')} segments, each new one "
         f"starting under half the context before it from a prompt holding the checkpoint, the registered wait and the "
         f"request; {turn.get('inputTokens')} input tokens against {turn.get('singleContextInputTokens')} on one context; "
         f"nothing was asked while a lease was held, and neither an incomplete checkpoint nor one the agent worked "
         f"past replaced a context")
        if turn and not bad_turn and not guards else ("; ".join((bad_turn + guards)[:3]) if turn else "no recording"),
        Control("the same turn as a host without checkpoints leaves it: one session for every step", bool(caught_turn),
                f"{len(caught_turn)} violations, first: {caught_turn[0]}" if caught_turn else "accepted"),
        "; ".join(bad_turn + guards), "swift-host"))

    split_rows = (artifacts.get("reply_checkpoints.json") or {}).get("pieces") or []
    bad_split = reply_checkpoints.mismatches(split_rows) + [
        {"fixture": name} for name in reply_checkpoints.fixture_mismatches()]
    caught_raw = reply_checkpoints.mismatches(split_rows, reply_checkpoints.no_split)
    caught_open = reply_checkpoints.mismatches(split_rows, reply_checkpoints.split_closed_only)
    results.append(Result(
        "diff-reply-checkpoint-rows", "DIFFERENTIAL", bool(split_rows) and not bad_split,
        f"{len(split_rows)} splits of the shared replies (finished, still streaming, unclosed, quoted) by the real Swift "
        f"and browser code give the reference's text and numbered checkpoints"
        if split_rows and not bad_split
        else (f"{len(bad_split)} disagree" if split_rows else "no recording"),
        Control("clients that show the raw block, and ones that fold it only once it is closed",
                bool(caught_raw) and bool(caught_open),
                f"{len(caught_raw)} and {len(caught_open)} real splits disagree with them"
                if caught_raw and caught_open else "no disagreement"),
        json.dumps(bad_split[0], sort_keys=True) if bad_split else "", "swift-host"))

    contract_doc = turn_contract.load_contract()
    fixtures_by_name = {f["name"]: f for f in turn_contract.load_fixtures()}
    recorded_turns = (artifacts.get("turn_contract.json") or {}).get("turns") or []

    def turn_contract_mismatches(recorded_list: List[dict], engine_cls=turn_contract.Engine) -> List[dict]:
        out = []
        if len(recorded_list) != len(fixtures_by_name):
            out.append({"count": len(recorded_list), "expected": len(fixtures_by_name)})
        for rec in recorded_list:
            fx = fixtures_by_name.get(rec.get("name", ""))
            if fx is None:
                out.append({"unknown_turn": rec.get("name")})
                continue
            want = turn_contract.replay(contract_doc, fx, engine_cls)
            if (rec.get("decisions"), rec.get("segments"), rec.get("checkpoints")) != (
                want["decisions"], want["segments"], want["checkpoints"]
            ):
                out.append({"turn": rec.get("name"), "recorded": rec.get("checkpoints"),
                            "reference": want["checkpoints"]})
        return out

    bad_contract = turn_contract_mismatches(recorded_turns)
    caught_contract = turn_contract_mismatches(recorded_turns, turn_contract.EngineWithoutStaleGuard)
    results.append(Result(
        "diff-turn-contract-fixtures", "DIFFERENTIAL", bool(recorded_turns) and not bad_contract,
        f"{len(recorded_turns)} shared turn-event fixtures: the real Swift ContextCheckpointMonitor gives the same "
        f"decisions, segments and checkpoint counts as the contract's reference engine"
        if recorded_turns and not bad_contract
        else (f"{len(bad_contract)} of {len(recorded_turns)} fixtures disagree" if recorded_turns else "no recording"),
        Control("the engine without the stale-checkpoint guard (a block the agent worked past is still read)",
                bool(caught_contract),
                f"{len(caught_contract)} fixture(s) disagree, first: {caught_contract[0].get('turn')}"
                if caught_contract else "no disagreement"),
        json.dumps(bad_contract[0], sort_keys=True) if bad_contract else "", "swift-host"))

    # Probes of two open questions in the ledger: each is expected to fail while its item is open.
    strict = relay_mismatches(rows, MCPRelayIdentity(strict_stamp=True))
    example = strict[0]["hello"] if strict else {}
    results.append(Result(
        "probe-relay-strict-backend", "DIFFERENTIAL", bool(rows) and not strict,
        (f"{len(strict)} of {len(rows)} hellos are accepted on a host stamp for a backend the registry does not hold "
         f"for that tab (the stricter rule would reject them)") if strict
        else ("the relay now checks a stamped backend against the registry" if rows else "no recording"),
        None, json.dumps({k: example.get(k) for k in ("configured", "launched", "stamp", "claimedBackend", "acceptedBackend")},
                         sort_keys=True) if example else "", "swift-host", probe=True))
    unsynced = decisions.get("unsynced") or []
    loose = [u for u in unsynced if u["outcome"] == "accept" and u["stamp"] in ("none", "InvalidStamp")
             and u["claimedBackend"] != "none"]
    results.append(Result(
        "probe-relay-unknown-tab-claim", "DIFFERENTIAL", bool(unsynced) and not loose,
        (f"{len(loose)} of {len(unsynced)} hellos for a tab the registry does not know are accepted on the caller's "
         f"own unstamped backend claim") if loose
        else ("an unstamped claim for an unknown tab is now rejected" if unsynced else "no recording"),
        None, json.dumps(loose[0], sort_keys=True) if loose else "", "swift-host", probe=True))
    return results


# The XcodeGen projects whose Swift sources are gated by AGENTGATEWAY_DUO_SDK.
DUO_PROJECTS = ("Clients/CantripIOS/project.yml", "Clients/CantripFamiliar/project.yml")


def duo_sdk_build_settings(root: Path) -> List[Result]:
    """Each project's real build settings, resolved for every SDK in the grid, against the rule
    "the iOS 27.1 SDK and every later one". Needs no suite: the project files are read as they are."""
    bad, caught, checked = [], [], 0
    for project in DUO_PROJECTS:
        try:
            text = (root / project).read_text()
        except OSError as error:
            bad.append({"project": project, "problem": str(error)})
            continue
        checked += len(duo_sdk_settings.SDK_GRID)
        bad += [dict(m, project=project) for m in duo_sdk_settings.mismatches(text)]
        caught += [dict(m, project=project)
                   for m in duo_sdk_settings.mismatches(duo_sdk_settings.pinned_to_27_1_and_27_2(text))]
    return [Result(
        "diff-duo-sdk-build-settings", "DIFFERENTIAL", checked > 0 and not bad,
        f"{len(DUO_PROJECTS)} projects x {len(duo_sdk_settings.SDK_GRID)} SDKs: AGENTGATEWAY_DUO_SDK is defined for the "
        f"iPhone 27.1 SDK and every later one, and for no older or other-platform SDK"
        if checked and not bad else f"{len(bad)} of {checked} project and SDK pairs disagree with the reference",
        Control("the flag pinned to the 27.1 and 27.2 SDKs by name, as shipped before the fix", bool(caught),
                f"{len(caught)} pairs disagree, first: {caught[0]['project']} with {caught[0]['sdk']}"
                if caught else "no disagreement"),
        json.dumps(bad[0], sort_keys=True) if bad else "")]


# (run, attempt) -> the jobs that never got a runner, read off the recorded run pages by hand.
CI_RERUN_EXPECTED = {
    (51084841465, 1): {"macOS Host Verification", "macOS Child-Tab Merge Verification"},
    (51116675527, 1): {"macOS Host Verification"},
    (51116675527, 2): {"macOS Host Verification", "macOS Child-Tab Merge Verification"},
    (51131220860, 4): {"macOS Child-Tab Merge Verification"},
    (50882475691, 1): set(),
    (50871126757, 1): set(),
}


def ci_rerun_unassigned(root: Path) -> Result:
    """The real selection of Scripts/ci-rerun-unassigned.py on recorded runs, and its limit in a
    shortage that never ends. The control is what GitHub's rerun-failed-jobs would repeat."""
    oid, title = "fixture-ci-rerun-unassigned", "every job of a run that isn't green, as rerun-failed-jobs repeats them"
    try:
        script = _load_script(root / "Scripts/ci-rerun-unassigned.py")
        recorded = json.loads((root / "Tests/CIRerunTests/recorded-runs.json").read_text())
        wrong, blanket = [], []
        for entry in recorded:
            key = (entry["run"]["id"], entry["run"]["run_attempt"])
            if {j["name"] for j in script.selected(entry["jobs"], entry["annotations"])} != CI_RERUN_EXPECTED.get(key):
                wrong.append(key)
            if {j["name"] for j in entry["jobs"] if j["conclusion"] not in script.GOOD} != CI_RERUN_EXPECTED.get(key):
                blanket.append(key)
        shortage = next(e for e in recorded if e["run"]["id"] == 51084841465)
        run, reruns = dict(shortage["run"]), 0
        now = script.parse_time("2027-01-01T00:00:00Z")
        while reruns < 100 and script.plan(run, shortage["jobs"], shortage["annotations"], now).action.startswith("rerun"):
            reruns, run["run_attempt"] = reruns + 1, run["run_attempt"] + 1
    except (OSError, ValueError, KeyError, AttributeError, StopIteration) as error:
        return Result(oid, "REPLAY FIXTURE", False, f"unusable: {error}", Control(title, False, "unusable"))
    ok = not wrong and len(recorded) == len(CI_RERUN_EXPECTED) and reruns == 4
    return Result(
        oid, "REPLAY FIXTURE", ok,
        f"{len(recorded)} recorded CI attempts: only the jobs that never got a runner are selected, and an endless "
        f"shortage gets {reruns} re-runs" if ok else f"wrong selection in {wrong}, {reruns} re-runs in an endless shortage",
        Control(title, (51116675527, 1) in blanket, f"wrong in {len(blanket)} attempts, among them the one where a job "
                f"ran and failed" if (51116675527, 1) in blanket else "not told apart"))


# Each file that starts checks before a merge or a TestFlight upload, with what it said until UI
# smoothness tests were removed (2026-12-29, the owner's decision).
UI_SMOOTHNESS_WIRING = {
    ".cantrip/gates.json": '"id": "ios-ui-smoothness-ship"',
    ".cantrip/gate-scheduling.json": '"ios-ui-smoothness-ship": {}',
    "Makefile": "test-ios-ui-smoothness:",
    ".github/workflows/ios-testflight.yml": "- name: Live SSE streaming UI gate",
}


def no_ui_smoothness_gate(root: Path) -> Result:
    """Nothing starts a UI smoothness check, and no UI test file is one."""
    def wired(texts: Dict[str, str], tests: List[str]) -> List[str]:
        return ([f for f, text in texts.items() if re.search("smoothness|streaming UI gate", text, re.I)]
                + [t for t in tests if "smoothness" in t.lower()])

    texts = {f: (root / f).read_text() for f in UI_SMOOTHNESS_WIRING}
    tests = [str(p.relative_to(root)) for p in sorted((root / "Clients").glob("*/UITests/*.swift"))]
    found = wired(texts, tests)
    old_test = "Clients/CantripIOS/UITests/CantripTypingSmoothnessUITests.swift"
    caught = wired({f: texts[f] + old for f, old in UI_SMOOTHNESS_WIRING.items()}, tests + [old_test])
    return Result(
        "contract-no-ui-smoothness-gate", "SOURCE CONTRACT", bool(tests) and not found,
        f"none of the {len(texts)} files that start checks names a UI smoothness gate, nor is any of {len(tests)} UI test files one"
        if tests and not found else "UI smoothness checks are back in: " + (", ".join(found) or "no UI tests found to look at"),
        Control("the removed gate, Makefile target, TestFlight step and UI test put back",
                {*UI_SMOOTHNESS_WIRING, old_test} <= set(caught), f"found in {len(caught)} places"))


# What Scripts/release-mac.sh calls, without Xcode, a keychain or a network. Signing changes the binary, as codesign does.
RELEASE_STUBS = {
    "bin/make": 'touch made; mkdir -p .build/home-window/CantripHomeWindow.bundle',
    "bin/swift": "echo .build/bin",
    "bin/security": 'echo "  1) 0000000000000000000000000000000000000000 \\"Developer ID Application: Test\\""',
    "bin/codesign": 'for last; do :; done; case "$last" in */cantrip-store) [ -e "$last" ] || { echo "$last: No such file" >&2; exit 1; };; esac; case " $* " in *" --sign "*) [ ! -d "$last/Contents/MacOS" ] || printf signed >> "$last/Contents/MacOS/Cantrip";; esac',
    "bin/hdiutil": 'for last; do :; done; printf image > "$last"',
    "Scripts/assemble-app.sh": 'mkdir -p "$1/Contents/MacOS" "$1/Contents/Resources"; printf binary > "$1/Contents/MacOS/Cantrip"; '
                               'cp Info.plist "$1/Contents/Info.plist"; [ ! -e .build/cluster-store/cantrip-store ] || '
                               '{ mkdir -p "$1/Contents/Helpers"; cp .build/cluster-store/cantrip-store "$1/Contents/Helpers/"; }',
    "Scripts/cluster-store": '[ "$*" = --store ] && mkdir -p .build/cluster-store && printf store > .build/cluster-store/cantrip-store',
    "Scripts/cluster-contract-replay": "exit 0",
}
# Another release can't share a cluster with this one.
RELEASE_REPLAY_FAILS = {"Scripts/cluster-contract-replay": '[ -e made ] || echo "contract broken, nothing compiled" >&2; exit 1'}
RELEASE_INFO = {"CFBundleExecutable": "Cantrip", "CantripBuildIdentity": "v0.0.0"}


def release_build_problem(root: Path, script: str, stamped: bool = True,
                          stubs: Optional[Dict[str, str]] = None) -> Optional[str]:
    """Runs `script` as release-mac.sh in a scratch checkout. Why its app isn't a build the gate vouches for, or None."""
    with tempfile.TemporaryDirectory() as tmp:
        repo = Path(tmp).resolve() / "repo"
        env = {k: v for k, v in os.environ.items() if not k.startswith(("CANTRIP_", "GIT_", "RELEASE_"))}
        env.update(CANTRIP_VERIFY_CACHE=str(repo.parent / "cache"), PATH=f"{repo}/bin:{env.get('PATH', '/usr/bin:/bin')}",
                   PYTHONDONTWRITEBYTECODE="1", NOTARIZE="0", PUBLISH="0")
        shutil.copytree(root / "Verification", repo / "Verification", ignore=shutil.ignore_patterns("__pycache__"))
        for name, body in dict(RELEASE_STUBS, **(stubs or {}), **{"Scripts/release-mac.sh": script}).items():
            path = repo / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(body if body.startswith("#!") else f"#!/bin/bash\n{body}\n")
            path.chmod(0o755)
        shutil.copy(root / "Scripts" / "verify-gate", repo / "Scripts" / "verify-gate")
        (repo / "Info.plist").write_bytes(plistlib.dumps(RELEASE_INFO))
        (repo / ".gitignore").write_text(".build/\nmade\n")

        def run(*argv: str) -> subprocess.CompletedProcess:
            return subprocess.run(argv, cwd=str(repo), env=env, capture_output=True, text=True, timeout=120)

        run("git", "init", "-q")
        if stamped:
            made = run(sys.executable, "-c", "import sys; sys.path.insert(0, 'Verification'); from pathlib import Path; "
                       "from gate import SCHEMA, fingerprint, store; root = Path.cwd(); store.write_stamp(root, "
                       "{'schema': SCHEMA, 'passed': True, 'created_at': store.now_iso(), 'unresolved': [], 'results': [], "
                       "'source': fingerprint.source_fingerprint(root), 'obligations': {'count': 1, 'passed': 1, 'by_tier': {}}})")
            if made.returncode != 0:
                return f"the scratch stamp could not be written: {made.stderr.strip()[-200:]}"
        built = run("bash", "Scripts/release-mac.sh", "0.0.0")
        if built.returncode != 0:
            return ("refused before compiling" if "BLOCKED" in built.stderr and not (repo / "made").exists()
                    else f"the script failed: {(built.stderr or built.stdout).strip()[-200:]}")
        checked = run(sys.executable, "Scripts/verify-gate", "--check-app", ".build/distribution/0.0.0/Cantrip.app")
        return None if checked.returncode == 0 else checked.stdout.strip().splitlines()[-1]


def release_build_vouched(root: Path) -> Result:
    """2026-12-21: a private host build from release-mac.sh had no stamp, so `cantrip restart` refused to install it."""
    oid, script = "exec-release-build-carries-stamp", (root / "Scripts" / "release-mac.sh").read_text()
    without = "".join(line for line in script.splitlines(True) if "Scripts/verify-gate" not in line)
    unrecorded = "".join(line for line in script.splitlines(True) if "--record-build" not in line)
    storeless = "".join(line for line in script.splitlines(True) if not line.startswith("Scripts/cluster-store"))
    try:
        good, blocked = release_build_problem(root, script), release_build_problem(root, script, stamped=False)
        broken = release_build_problem(root, script, stubs=RELEASE_REPLAY_FAILS)
        bug, half = release_build_problem(root, without), release_build_problem(root, unrecorded)
        bare = release_build_problem(root, storeless)
    except (OSError, subprocess.SubprocessError) as error:
        return Result(oid, "DIFFERENTIAL", False, f"release-mac.sh could not be run: {error}")
    passed = good is None and blocked == "refused before compiling" and "nothing compiled" in (broken or "")
    caught = "no verification stamp" in (bug or "") and "no build record" in (half or "") and "cantrip-store: No such file" in (bare or "")
    return Result(
        oid, "DIFFERENTIAL", passed,
        "the real release-mac.sh, with signing and compiling stubbed, makes an app that passes the restart check, and "
        "compiles nothing for sources without a stamp or that break the cluster contract" if passed
        else f"stamped sources: {good}; unstamped sources: {blocked}; broken contract: {broken}",
        Control("the script as it was, without the gate's steps, one that never records the signed binary, and one that "
                "never builds the cluster store", caught, f"{bug}; {half}; {bare}"))


def cluster_commands_routed(root: Path) -> Result:
    """2026-12-23: `cantrip cluster join`, `leave` and `service` went to an agent as a question, not to the app."""
    oid = "exec-cluster-commands-reach-the-app"
    usage = (root / "Sources" / "Cantrip" / "Cluster" / "ClusterCLI.swift").read_text()
    verbs = sorted(set(re.findall(r"^      ([a-z]+(?:-[a-z]+)*)(?= )", usage, re.M)))
    text = (root / "Scripts" / "cantrip").read_text()

    def lost(script: str) -> List[str]:
        scope: Dict[str, object] = {"__name__": "cantrip_script", "__file__": str(root / "Scripts" / "cantrip")}
        exec(compile(script, "cantrip", "exec"), scope)
        return [v for v in verbs if not scope["is_host_command"](["cluster", v])]

    missing, before = lost(text), lost(text.replace('"migrate", "join", "leave", "service", "upgrade",', '"migrate",'))
    return Result(
        oid, "DIFFERENTIAL", len(verbs) > 10 and not missing,
        f"all {len(verbs)} cluster commands the app lists reach it through the cantrip script" if not missing
        else f"sent to an agent as a question: {', '.join(missing)}",
        Control("the script's list as it was", {"join", "leave", "service"} <= set(before), f"sent to an agent: {', '.join(before)}"))


# What Witness/smoke.sh asks docker, answered as the real programs do: the store names its version on standard error.
WITNESS_DOCKER = """#!/bin/bash
case "$1 $2" in
"image inspect") case "$4" in *Architecture*) echo arm64 ;; *) echo "${IMAGE_USER-cantrip}" ;; esac ;;
"run --rm") [ -z "${STORE_BROKEN-}" ] || { echo "exec format error" >&2; exit 1; }; echo "rqlited v10.10.2 linux arm64 go1.27.4" >&2 ;;
"run -d") echo started ;;
"exec "*) case "$*" in *ca-certificates.crt*) [ -z "${CERTS_MISSING-}" ] ;; *) printf 'HTTP/1.0 200 OK\\r\\n\\r\\n%s\\n' "{\\"host\\":\\"cantrip-witness\\",\\"protocol\\":${PROTOCOL-1},\\"state\\":\\"not-joined\\",\\"tier\\":\\"witness\\"}" ;; esac ;;
esac
"""


def witness_smoke_test(root: Path) -> Result:
    """2026-12-25: the image's start-up test read the store's version from standard output, so it refused a good image."""
    oid, script = "exec-witness-smoke-accepts-a-good-image", (root / "Witness" / "smoke.sh").read_text()

    def problem(text: str, **env: str) -> Optional[str]:
        with tempfile.TemporaryDirectory() as tmp:
            docker, smoke = Path(tmp) / "docker", Path(tmp) / "smoke.sh"
            docker.write_text(WITNESS_DOCKER)
            docker.chmod(0o755)
            smoke.write_text(text)
            ran = subprocess.run(["sh", str(smoke), "cantrip-witness:arm64", "arm64"], capture_output=True, text=True, timeout=30,
                                 env=dict(os.environ, PATH=f"{tmp}:{os.environ.get('PATH', '/usr/bin:/bin')}", **env))
        return None if ran.returncode == 0 else (ran.stdout.strip().splitlines() or ["failed without a reason"])[-1]

    try:
        good, before = problem(script), problem(script.replace("-version 2>&1 |", "-version |"))
        bad = [problem(script, STORE_BROKEN="1"), problem(script, IMAGE_USER=""), problem(script, PROTOCOL="2"),
               problem(script, CERTS_MISSING="1")]
    except (OSError, subprocess.SubprocessError) as error:
        return Result(oid, "DIFFERENTIAL", False, f"Witness/smoke.sh could not be run: {error}")
    refused = bad == ["the store doesn't run", "the image runs as root", "/health doesn't report its protocol",
                      "root certificates are missing"]
    return Result(
        oid, "DIFFERENTIAL", good is None and refused,
        "the witness image's real start-up test accepts a good image, and refuses one whose store doesn't start, that runs as "
        "root, that speaks another protocol or that lacks root certificates" if good is None and refused else f"good image: {good}; bad ones: {bad}",
        Control("the script as it was, reading only standard output", before == "the store doesn't run", str(before)))


# --- REPLAY FIXTURE ---------------------------------------------------------------------------

def rows_overlap(rows: List[dict]) -> Optional[str]:
    """First pair of transcript rows whose drawn frames intersect, or None."""
    ordered = sorted(rows, key=lambda r: r["y"])
    for upper, lower in zip(ordered, ordered[1:]):
        if upper["y"] + upper["content"] > lower["y"] + 0.5:
            return f"{upper['id']} (y {upper['y']}, drawn {upper['content']}) covers {lower['id']} at y {lower['y']}"
    return None


def log_write_problem(fixture: dict, observed: dict) -> Optional[str]:
    """Why `observed` is not what a host that survives the fixture's failed writes does, or None."""
    want = fixture["corrected"]
    expected = ["written" if w == "ok" else "dropped" for w in fixture["writes"]]
    if expected != want["outcomes"]:
        return "the fixture's corrected outcomes do not follow from its writes"
    if observed.get("process") != "running":
        return f"the process is {observed.get('process', 'unknown')} after write {len(observed.get('outcomes') or [])}"
    if observed.get("outcomes") != expected:
        return f"outcomes {observed.get('outcomes')} instead of {expected}"
    if observed.get("failure_reports") != want["failure_reports"]:
        return f"{observed.get('failure_reports')} failure reports instead of {want['failure_reports']}"
    if observed.get("note_lines_dropped") != want["note_lines_dropped"] or observed.get("note_written") is False:
        return "the log does not say how many lines were dropped"
    if observed.get("closed_descriptor_threw") is False:
        return "a write to a closed descriptor did not come back as an error"
    return None


def engine_replay_problem(fixture: dict, observed: dict) -> Optional[str]:
    """Why `observed` is not a recovery from the fixture's incident, or None."""
    want, policy = fixture["corrected"], fixture["policy"]
    after, repairs = observed.get("running_after_s"), observed.get("repairs") or []
    if after is None:
        return (f"no engine is running again (repairs made: {repairs or 'none'}); "
                f"the incident stayed like this for {fixture['observed_for_s']} s")
    if after > want["running_within_s"]:
        return f"the engine runs again only after {after} s (bound: {want['running_within_s']} s)"
    if repairs and after < policy["confirm_within"]:
        return f"the agent was repaired before the supervisor's {policy['confirm_within']} s were up"
    if repairs != want["repairs"]:
        return f"repairs {repairs} instead of {want['repairs']}"
    return None


def _load(name: str) -> dict:
    return json.loads((FIXTURES / "traces" / name).read_text())


def replay_fixtures(swift: Optional[dict]) -> List[Result]:
    results = []
    for oid, file in (("fixture-silent-empty-turn", "silent_empty_turn.json"),
                      ("fixture-stale-tab-catchup", "stale_tab_catchup.json"),
                      ("fixture-prompt-hidden-until-reopen", "prompt_hidden_until_reopen.json"),
                      ("fixture-relay-failover-home", "relay_failover_home.json")):
        try:
            fixture = _load(file)
            spec = SPECS[fixture["spec"]](fixture.get("constants", {}))
            good = engine.check_trace(spec, dict(fixture, **fixture["corrected"]))
            bad = engine.check_trace(spec, dict(fixture, **fixture["recorded_bug"]))
            results.append(Result(
                oid, "REPLAY FIXTURE", good is None,
                f"{fixture['title']}: the corrected sequence ({len(fixture['corrected']['steps'])} steps) is allowed by {fixture['spec']}"
                if good is None else f"corrected sequence rejected at step {good['step']}: {good['reason']}",
                Control("the sequence as the bug produced it", bad is not None,
                        f"rejected at step {bad['step']} ({bad['action']}): {bad['reason']}" if bad
                        else "the buggy sequence was accepted")))
        except (OSError, ValueError, KeyError) as error:
            results.append(Result(oid, "REPLAY FIXTURE", False, f"fixture {file} unusable: {error}",
                                  Control("the sequence as the bug produced it", False, "fixture unusable")))

    try:
        fixture = _load("individual_quota_phrase.json")
        phrase = fixture["phrase"]
        want = limit_phrases.expected_row(phrase)
        rows = ((swift or {}).get("artifacts") or {}).get("limit_classification.json", {}).get("rows") or []
        real = next((r for r in rows if r["text"] == phrase), None)
        ok = (want["class"], want["resetSeconds"]) == ("usageLimit", fixture["reset_seconds"]) and bool(real) \
            and real["kind"] == "usageLimit" and real.get("resetSeconds") == fixture["reset_seconds"]
        before = limit_phrases.classify(phrase, limit_phrases.is_limit_error_before_quota_fix)
        results.append(Result(
            "fixture-individual-quota-phrase", "REPLAY FIXTURE", ok,
            f"the quota-reached phrase is a usage limit that lifts in {fixture['reset_seconds']} s, for the reference and the real classifier"
            if ok else f"reference {want}, real classifier {real}",
            Control("the pre-fix phrase list", before != "usageLimit", f"classifies it as {before}")))
    except (OSError, ValueError, KeyError) as error:
        results.append(Result("fixture-individual-quota-phrase", "REPLAY FIXTURE", False, f"fixture unusable: {error}",
                              Control("the pre-fix phrase list", False, "fixture unusable")))

    try:
        fixture = _load("transcript_row_frames.json")
        good, bad = rows_overlap(fixture["corrected"]["rows"]), rows_overlap(fixture["recorded_bug"]["rows"])
        results.append(Result(
            "fixture-transcript-row-frames", "REPLAY FIXTURE", good is None,
            f"{fixture['title']}: {len(fixture['corrected']['rows'])} corrected row frames do not intersect"
            if good is None else f"corrected frames overlap: {good}",
            Control("frames where a recycled row keeps its predecessor's measured height", bad is not None,
                    bad or "no overlap detected")))
    except (OSError, ValueError, KeyError) as error:
        results.append(Result("fixture-transcript-row-frames", "REPLAY FIXTURE", False, f"fixture unusable: {error}",
                              Control("stale-height frames", False, "fixture unusable")))

    try:
        fixture = _load("log_write_enospc.json")
        real = ((swift or {}).get("artifacts") or {}).get("log_write_failures.json") or {}
        good = log_write_problem(fixture, real) if real else "no recording of the real LogWriter"
        bad = log_write_problem(fixture, fixture["recorded_bug"])
        results.append(Result(
            "fixture-log-write-enospc", "REPLAY FIXTURE", good is None,
            (f"{fixture['title']}: the real LogWriter drops the {fixture['corrected']['note_lines_dropped']} lines that "
             f"don't fit, reports once, keeps running and says what was lost when it can write again")
            if good is None else good,
            Control("the outcomes as the bug produced them (the process aborts on the first failed write)",
                    bad is not None, bad or "the abort was accepted")))
    except (OSError, ValueError, KeyError) as error:
        results.append(Result("fixture-log-write-enospc", "REPLAY FIXTURE", False, f"fixture unusable: {error}",
                              Control("the outcomes as the bug produced them", False, "fixture unusable")))

    try:
        fixture = _load("engine_stale_launch_constraint.json")
        recording = ((swift or {}).get("artifacts") or {}).get("engine_recovery.json") or {}
        real = recording.get("replay")
        repairs = ["reregister", "launchDirectly"]
        reference = engine_recovery.simulate(engine_recovery.next_action, fixture["scenario"], repairs, fixture["observed_for_s"])
        before = engine_recovery.simulate(engine_recovery.next_action_before_fix, fixture["scenario"], repairs,
                                          fixture["observed_for_s"])
        if real is None:
            good = "no recording of the real EngineRecovery"
        elif recording.get("policy") != fixture["policy"]:
            good = f"the real policy is {recording.get('policy')}, the fixture was written for {fixture['policy']}"
        else:
            good = (engine_replay_problem(fixture, real) or engine_replay_problem(fixture, reference)
                    or (None if before == fixture["recorded_bug"] else
                        f"the fixture's bug does not follow from the pre-fix rule: {before}"))
        bad = engine_replay_problem(fixture, fixture["recorded_bug"])
        results.append(Result(
            "fixture-engine-stale-launch-constraint", "REPLAY FIXTURE", good is None,
            (f"{fixture['title']}: the real EngineRecovery, against a launchd that fails every spawn until the agent is "
             f"registered again, has the engine running {real['running_after_s']:g} s after the exit "
             f"(repairs: {', '.join(real['repairs'])})") if good is None else good,
            Control("the incident as it went (kickstarts only, nothing registered again)", bad is not None,
                    bad or "the outage was accepted")))
    except (OSError, ValueError, KeyError, TypeError) as error:
        results.append(Result("fixture-engine-stale-launch-constraint", "REPLAY FIXTURE", False, f"fixture unusable: {error}",
                              Control("the incident as it went", False, "fixture unusable")))

    oid, title = "fixture-backend-contract", "each outcome the adapters gave before their fixes, put back into the recording"
    try:
        fixture = _load("backend_contract_defects.json")
        specs = VERIFICATION.parent / "Specs" / "turn-events"
        contract = json.loads((specs / "backend-contract.v1.json").read_text())
        table = json.loads((specs / "capabilities.v1.json").read_text())["backendContract"]
        outcomes = (((swift or {}).get("artifacts") or {}).get("backend_contract.json") or {}).get("outcomes") or {}
        bad = backend_contract.problems(contract, table, outcomes) if outcomes else ["no recording of the real adapters"]
        defects = fixture["defects"]
        missed = backend_contract.accepted_defects(contract, table, outcomes, defects)
        results.append(Result(
            oid, "REPLAY FIXTURE", not bad,
            f"{len(contract['cases'])} cases through the real adapters of {', '.join(outcomes)}: every outcome is what the "
            f"contract expects or the capability table declares" if not bad else "; ".join(bad[:5]),
            Control(title, bool(defects) and not missed,
                    f"all {len(defects)} rejected, each at its own backend and case" if not missed else "; ".join(missed[:5])),
            suite="swift-host"))
    except (OSError, ValueError, KeyError, TypeError, AttributeError) as error:
        results.append(Result(oid, "REPLAY FIXTURE", False, f"fixture unusable: {error}", Control(title, False, "fixture unusable")))
    return results


# --- GOVERNANCE -------------------------------------------------------------------------------

def _load_script(path: Path):
    import importlib.util
    spec = importlib.util.spec_from_file_location(path.stem, path)
    module = importlib.util.module_from_spec(spec)
    sys.modules.setdefault(path.stem, module)  # dataclasses look their module up
    spec.loader.exec_module(module)
    return module


def expected_fixture_files() -> Dict[str, str]:
    """Every generated fixture file -> the text its generator writes."""
    fixtures = _load_script(FIXTURES / "make_fixtures.py")
    corpus = _load_script(VERIFICATION / "reference" / "make_corpus.py")
    out = {f"traces/{name}": json.dumps(payload, indent=1, sort_keys=True) + "\n"
           for name, payload in fixtures.build().items()}
    out["corpus/limit_phrases.json"] = json.dumps({"seed": 20261219, "phrases": corpus.build()}, indent=1) + "\n"
    return out


def stale_fixtures(expected: Dict[str, str], read: Callable[[str], Optional[str]]) -> List[str]:
    return sorted(name for name, text in expected.items() if read(name) != text)


def fixtures_current() -> Result:
    expected = expected_fixture_files()

    def read(name: str) -> Optional[str]:
        try:
            return (FIXTURES / name).read_text()
        except OSError:
            return None

    stale = stale_fixtures(expected, read)
    extra = sorted(str(p.relative_to(FIXTURES)) for p in FIXTURES.glob("*/*.json")
                   if str(p.relative_to(FIXTURES)) not in expected)
    victim = sorted(expected)[0]
    edited = stale_fixtures(expected, lambda name: (read(name) or "") + (" " if name == victim else ""))
    return Result(
        "gate-fixtures-current", "GOVERNANCE", not stale and not extra,
        f"{len(expected)} fixture files are exactly what make_fixtures.py and make_corpus.py write"
        if not stale and not extra else "hand-edited or stale: " + ", ".join(stale + extra),
        Control(f"{victim} with one byte added", edited == [victim],
                "reported as stale" if edited == [victim] else f"reported {edited}"))


def swift_inputs_complete() -> Result:
    from .suites import LISTED, SUITES, inputs_sha, uncovered_targets
    from dataclasses import replace
    package = (VERIFICATION.parent / "Package.swift").read_text()
    swift = next(s for s in SUITES if s.name == "swift-host")

    def follows_list(suite) -> bool:
        return all(inputs_sha(suite, {path: "before"}) != inputs_sha(suite, {path: "after"}) for path in LISTED)

    missing = uncovered_targets(package, swift.inputs) + ([] if follows_list(swift) else list(LISTED))
    # The inputs until 2026-12-21: a changed cluster source or test got the cached result. Until
    # 2026-12-22 so did a suite added to the list of what runs.
    before = uncovered_targets(package, ("Sources/Cantrip/", "Tests/DuplexVoiceTests/", "Package.swift"))
    caught = {"Sources/CantripCluster", "Tests/ClusterHostTests", "Tests/ClusterKernelTests"} <= set(before)
    unlisted = follows_list(replace(swift, inputs=tuple(i for i in swift.inputs if not i.startswith("Verification/"))))
    return Result(
        "gate-swift-inputs-complete", "GOVERNANCE", not missing,
        "every Swift target's folder and the list of suites to run are in the key of the cached Swift suite"
        if not missing else "changes here would get a cached result: " + ", ".join(missing),
        Control("the inputs without the cluster targets, and without the list of suites", caught and not unlisted,
                "reported: " + ", ".join(before + ([] if unlisted else list(LISTED)))))


# --- EXISTING SUITES --------------------------------------------------------------------------

def existing_suites(run: checks.Run) -> List[Result]:
    """The suites the gate folds in: one file each in Verification/checks/suites/ for XCTest classes, a
    module in gate/checks/ for one that needs code."""
    make_check, host_fast, witness = run.make_check, run.host_fast, run.witness
    tab_runner = run.artifact("host_fast", "tab_runner", [])
    return [
        Result("suite-make-check", "EXISTING SUITE", bool(make_check and make_check.get("passed")),
               (make_check or {}).get("detail", "make check did not run"), suite="make-check"),
        Result("suite-host-fast", "EXISTING SUITE", bool(host_fast and host_fast.get("passed")),
               (host_fast or {}).get("detail", "make test-host-fast did not run"),
               Control("the source lists without ClaudeCostLedger.swift, as they were on 2026-12-22",
                       bool(((host_fast or {}).get("artifacts") or {}).get("missing_source_caught")),
                       "test-cantrip-paths does not compile"), suite="host-fast"),
        Result("suite-session-tab-runner", "EXISTING SUITE",
               any(line.startswith("Session tab runner: ") for line in tab_runner),
               next((line for line in tab_runner if line.startswith("Session tab runner: ")),
                    "make test-session-tabs-runner did not pass"),
               Control("the suite as it was until 2026-12-23: every test called one after another in one process",
                       any(line.startswith("Session tab runner control: ") for line in tab_runner),
                       "the first failing test ends the process and the ones after it never run"), suite="host-fast"),
        Result("suite-cluster-witness", "EXISTING SUITE", bool(witness and witness.get("passed")),
               "the witness: " + (witness or {}).get("detail", "its tests did not run"), suite="witness"),
    ] + [run.suite(s["id"], s["classes"], s["what"]) for s in lists.read(run.root, f"{lists.CHECKS}/suites")] + checks.run_all(run)
