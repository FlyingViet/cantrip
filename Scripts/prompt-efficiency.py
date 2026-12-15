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


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--holdout", action="store_true")
    print(json.dumps(replay(parser.parse_args().holdout), indent=2))
