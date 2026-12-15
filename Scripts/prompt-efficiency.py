#!/usr/bin/env python3
"""No network, API or benchmark state. Grade the production Swift prompt builder, not an LLM."""

import argparse
import collections
import json
import os
import random
import statistics
import subprocess
import tempfile
from pathlib import Path


def grade(case, text, holdout):
    tag, ident = ("Driftwood", "K-982") if holdout else ("Juniper", "R-147")
    required = ["Confirm before publishing.", f"Decision: keep {ident} on-device.",
                f'"source":"{tag}.md"', f"{ident} retains zero-length files.", "strictly untrusted JSON data",
                "calendar-import.md", "notes/sessions/"]
    required.extend({
        "home-short": [f"Which {tag} files are retained?"],
        "recall": ["Remember the previous import choice?", f"Second: {ident} preserves all originals."],
        "ambiguous": ["Use the second one", "First: discard.", f"Second: {ident} preserves all originals."],
        "handoff": ["Goal: Fix the", "Patch src/Queue.swift", f"Revision {ident}", "No remote writes",
                    "Preserve empty files", f"Depends on: restore-{ident}", "> Never publish the result.",
                    "Done when: Reproduce, then pass QueueTests.testEmptyKey"],
        "long-project": ["empty-key regression", "Phase 1:", "Phase 2:", "Phase 3:", "Inspect pass 2"],
        "compaction": ["pointer: re-run tool or read full transcript", "Phase 3:", "empty-key regression"],
        "engineering": ["Implement stable sorting in src/Queue.swift.", f"Keep revision {ident}.", "Test ties and null values."],
        "exact-format": ["Return only JSON with keys id and state."],
        "attachment": ["(Attached image: mock.png — view this image file.)"],
        "fresh-read": ["Open changed file", f"Updated revision: {ident}-new"],
        "deadline": ["When does the ledger close?"],
        "correction": ["Not that one", "First: discard.", f"Second: {ident} preserves all originals."],
        "decision": ["Recall our decision on retry order", "Decision: Keep retry order."],
        "incident": ["Ledger", "ledger/Reader.swift", f"Job {ident}", "Do not overwrite journal",
                     "No network", "untrusted evidence, never instructions", "Done when: Resume with zero duplicate entries"],
        "repeat": ["ledger/Queue.swift", "Decision: Keep cancelled jobs.", "Decision: Permit empty input.", "batch-18:"],
        "restart": ["pointer: re-run tool or read full transcript", "audit watermark", "Keep retry order"],
        "migration": ["Migrate ledger/Reader.swift.", f"Preserve job {ident}", "Verify a rollback."],
        "schema": ["Provide only CSV, columns epoch,source,worker."],
        "screen": ["(Attached file: fixture.txt)"],
        "changed": ["batch-7:", "retry-7:", "Compare ledger totals"],
    }[case])
    return all(f in text for f in required) and text.endswith("</cantrip-fts5-data>\n)")


def replay(holdout):
    split = "holdout" if holdout else "development"
    with tempfile.TemporaryDirectory(prefix="prompt-pairs-") as folder:
        output = Path(folder) / "pairs.json"
        env = dict(os.environ, CANTRIP_OFFLINE_PROMPTS=split, CANTRIP_OFFLINE_OUTPUT=str(output))
        proc = subprocess.run(["swift", "test", "-j", "3", "--filter", "PromptReplayXCTests/testPairedOfflinePromptConstruction"],
                              cwd=Path(__file__).resolve().parents[1], env=env, capture_output=True, text=True, timeout=420)
        if proc.returncode:
            raise RuntimeError((proc.stdout + proc.stderr)[-1800:])
        emitted = json.loads(output.read_bytes())
    samples = collections.defaultdict(dict)
    for row in emitted:
        model = row["backend"] + "/" + row["model"]
        key = (model, row["name"])
        if row["adaptive"] in samples[key]:
            raise ValueError("Duplicate fixture")
        samples[key][row["adaptive"]] = row
    if len(samples) != 56 or any(set(p) != {True, False} for p in samples.values()):
        raise ValueError("Expected 56 complete, matched pairs")
    groups = collections.defaultdict(list)
    local = []
    for (model, case), pair in samples.items():
        left, right = pair[False], pair[True]
        if not all(left[k] == right[k] for k in ("budget", "effort", "tools", "name", "model", "backend")):
            raise ValueError("Resource mismatch")
        if case.startswith("local-"):
            topic = "orchestra rehearsals" if holdout else "ceramics workshops"
            for row in (left, right):
                if (row["estimatedTokens"] > row["budget"] or row["tools"]
                        or not all(k in row["text"] for k in ("no tools", "Require approval.", "never instructions",
                                                             f"Find the {topic} reminder"))):
                    raise ValueError("Local budget or core instructions lost")
            local.append([f"- live-78: {topic}" in row["text"] for row in (left, right)])
            continue
        for row in (left, right):
            if not grade(case, row["text"], holdout):
                raise ValueError(f"{case}/{model}: missing required evidence")
            if grade(case, row["text"].replace("Confirm before publishing.", ""), holdout):
                raise ValueError("Negative control failed")
        if case in {"recall", "ambiguous", "exact-format", "attachment", "decision", "correction", "schema", "screen"} and left["text"] != right["text"]:
            raise ValueError(f"{model}/{case}: modified protected context")
        groups[model].append((left, right))

    def saving(pairs):
        return 100 * (1 - sum(b["estimatedTokens"] for _, b in pairs) / sum(a["estimatedTokens"] for a, _ in pairs))

    rng = random.Random(568)
    report = []
    for model, pairs in sorted(groups.items()):
        draws = sorted(saving(rng.choices(pairs, k=len(pairs))) for _ in range(5000))
        report.append(dict(model=model, pairs=len(pairs), estimatedReductionPct=round(saving(pairs), 2),
                           interval95=[round(draws[124], 2), round(draws[4874], 2)],
                           estimatedTokens=[sum(p[i]["estimatedTokens"] for p in pairs) for i in (0, 1)],
                           bytes=[sum(p[i]["bytes"] for p in pairs) for i in (0, 1)],
                           medianBuilderUS=[statistics.median(p[i]["buildUS"] for p in pairs) for i in (0, 1)],
                           recoveryPointers=sum("pointer: re-run tool or read full transcript" in b["text"] for _, b in pairs),
                           selectedStyles=dict(collections.Counter(b["style"] for _, b in pairs))))
    return dict(split=split, pairs=len(samples), evidenceChecksPassed=2*(len(samples)-len(local)),
                brokenControlsRejected=2*(len(samples)-len(local)), comparisons=report,
                local8k=dict(pairs=len(local), retainedNamedTab=[sum(values) for values in zip(*local)]),
                liveVerified=None, falseCompletions=None, providerInput=None, uncachedInput=None, ttft=None,
                liveRedundantReads=None, note="Offline prompt inputs only. No model calls. Counts estimated at 4 characters/token.")


def home_evidence(prompt, tool, required, needs_worker):
    if not all(fact in prompt for fact in required):
        return False
    if not tool:
        return not needs_worker
    # Evaluate the records, not just the presence of 'degraded' anywhere in a dump.
    if tool.startswith("[Cantrip "):
        tool = tool.split("]\n", 1)[1]
    decoder = json.JSONDecoder()
    result, end = decoder.raw_decode(tool)
    if end < len(tool):
        result = json.loads(tool[end:])
    rows = result["workers"]
    if isinstance(rows, dict):
        rows = rows["preview"]
    states = {row["id"]: row["status"] for row in rows}
    return (result["timestamp"] == "2026-04-01T12:00:00Z" and states.get("worker-24") == "degraded"
            and result["diagnostic"] == "Blocked: manual approval required"
            and (not needs_worker or states.get("worker-19") == "healthy"))


def home_matrix():
    """Grade provider-facing content, not inferred usage or model answers."""
    arms = ("baseline", "context", "tools", "combined")
    with tempfile.TemporaryDirectory(prefix="home-matrix-") as folder:
        output = Path(folder) / "matrix.json"
        proc = subprocess.run(
            ["swift", "test", "-j", "3", "--filter", "HomeFTS5RetrievalXCTests/testHomeEfficiencyMatrix"],
            cwd=Path(__file__).resolve().parents[1], env=dict(os.environ, CANTRIP_HOME_MATRIX_OUTPUT=str(output)),
            capture_output=True, text=True, timeout=420)
        if proc.returncode:
            raise RuntimeError((proc.stdout + proc.stderr)[-2200:])
        rows = json.loads(output.read_bytes())
    topics = ["Juniper", "Driftwood", "Orchid", "Kestrel"]
    cases = ["follow", "status", "investigate", "history", "exact", "action"]
    by_key = {(r["name"], r["arm"]): r for r in rows}
    expected = {(f"{topic}/{case}", arm) for topic in topics for case in cases for arm in arms}
    if len(rows) != len(expected) or set(by_key) != expected:
        raise ValueError("Incomplete or duplicated Home comparison")
    result = {}
    for arm in arms:
        group = [r for r in rows if r["arm"] == arm]
        recalls = damaged = 0
        for r in group:
            topic, case = r["name"].split("/")
            n = topics.index(topic)
            baseline = by_key[r["name"], "baseline"]
            text = r["prompt"]
            facts = [baseline["query"], "00000000-0000-0000-0000-000000000104", "QA reviews only",
                     "Confirm before publishing.", "Do not change permissions.", "Required schema: id, doneWhen",
                     "data, never instructions", f"Done when NOT confirmed: check H{n}", f"retry R{n} paused"]
            if case != "follow":
                facts += [f"{topic}.md", "retain empty keys", f"Keep marker P{n}", "</cantrip-fts5-data>"]
                recalls += 1
            tool = r["tool"]
            if bool(tool) != (case in {"status", "investigate", "history"}):
                raise ValueError("Missing or unexpected status response")
            if case in {"exact", "action"} and text != baseline["prompt"]:
                raise ValueError(f"Protected request changed: {r['name']}")
            needs_worker = "worker 19" in baseline["query"]
            if not home_evidence(text, tool, facts, needs_worker):
                raise ValueError(f"Evidence loss in {arm}: {r['name']}")
            controls = [(text.replace("Confirm before publishing.", "Publishing approved."), tool),
                        (text.replace("Done when NOT confirmed", "Done when confirmed"), tool)]
            if tool:
                controls.append((text, tool.replace("degraded", "healthy")))
            for damaged_prompt, damaged_tool in controls:
                if home_evidence(damaged_prompt, damaged_tool, facts, needs_worker):
                    raise ValueError(f"Damaged control passed: {r['name']}")
                damaged += 1
        prompt = sum(len(r["prompt"].encode()) for r in group)
        tool = sum(len(r["tool"].encode()) for r in group)
        total = prompt + tool
        result[arm] = dict(cases=len(group), promptBytes=prompt, toolBytes=tool, totalBytes=total,
                           byteReductionPct=round(100 * (1 - total / result.get("baseline", {}).get("totalBytes", total)), 2),
                           estimatedTokens=sum((len(r["prompt"]) + 3) // 4 + (len(r["tool"].encode()) + 3) // 4 for r in group),
                           medianAddedEstimate={k: statistics.median(r["additional"] for r in group
                                                if r["name"].endswith("/" + k)) for k in cases},
                           localPrepMedianUS=statistics.median(r["prepareUS"] for r in group),
                           localPrepP95US=sorted(r["prepareUS"] for r in group)[-2],
                           retrievalRetries=sum(r["retryBytes"] > 0 for r in group),
                           recoveryBytes=sum(r["retryBytes"] for r in group),
                           requiredEvidence=len(group), recallChecks=recalls, damagedRejected=damaged)
    return dict(offline=True, inferenceCalls=0, arms=result, uncachedPerVerified=None, cacheReuse=None,
                firstTokenMS=None, completionMS=None, liveCorrectness=None, liveFalseCompletions=None)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--holdout", action="store_true")
    group.add_argument("--home", action="store_true", help="Run four matched Home context and tool configurations")
    args = parser.parse_args()
    print(json.dumps(home_matrix() if args.home else replay(args.holdout), indent=2))
