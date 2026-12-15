"""Offline report for the separate 75-attempt Claude cohort; no pooled Codex estimates."""

import argparse
import json
from collections import Counter
from pathlib import Path

from matched import PAUSE_SHA, PINS, PLAN, STATE, client, key, validate
from analysis import ARMS, paired, ratio, scoreboard


def metrics(rows):
    values = scoreboard(rows)
    # Five tasks have only two remaining repetitions; the original all-three denominator is wrong.
    del values["All three / mixed / none"]
    del values["Verified, first repetition"]
    del values["Timeouts"]
    seen = Counter(r["task"] for r in rows)
    wins = Counter(r["task"] for r in rows if r["passed"])
    values["Passed every included repetition"] = ratio(sum(wins[t] == n for t, n in seen.items()), len(seen))
    values["Timeouts"] = sum(r["status"] == "timeout" for r in rows)
    values["Steering delivered"] = sum(bool(r.get("steered")) for r in rows)
    values["Compactions observed"] = sum(bool(r.get("compact", {}).get("compacted")) for r in rows)
    return values


def report(state):
    cfg = state["config"]
    if (cfg["provider"], cfg["model"], cfg["effort"], cfg["seconds"], cfg["originalPause"]) != (
            "claude.ai", client.MODEL, client.EFFORT, 150, PAUSE_SHA) or \
            cfg["order"] != [key(*e) for e in PLAN] or \
            {k: v["commit"] for k, v in cfg["bundles"].items()} != PINS:
        raise ValueError("Not the pinned Claude study")
    validate({**state, "pending": None}, cfg)
    rows = state["rows"]
    counts = Counter(r["arm"] for r in rows)
    lines = ["# Claude Code matched follow-up", "",
             f"{len(rows)}/75 scored; " + ", ".join(f"{a} {counts[a]}/25" for a in ARMS)
             + f". {len(state['infra'])} unscored infrastructure stops.", ""]
    if len(rows) != 75 or state.get("pending"):
        return "\n".join(lines + ["Incomplete; no comparative estimates.", ""])
    if any(counts[a] != 25 for a in ARMS):
        raise ValueError("Unmatched configurations")
    lines.extend([
        f"{cfg['version']}, {cfg['model']}, {cfg['effort']} effort. 25 task/repetition blocks across 10 tasks. "
        "Each arm has the same 150 s deadline. No Codex results are included.", "",
        "| Measure | Standalone | Original Cantrip | Improved Cantrip |",
        "|---|---:|---:|---:|",
    ])
    by_arm = [metrics([r for r in rows if r["arm"] == arm]) for arm in ARMS]
    for name in by_arm[0]:
        lines.append("| " + " | ".join([name] + [str(group[name]) for group in by_arm]) + " |")
    lines.extend(["", "## Improved minus comparator", "",
                  "| Comparator | Verified pp | Mean seconds | Verified per hour |",
                  "|---|---:|---:|---:|"])
    for arm in ARMS[:2]:
        values = paired(rows, arm)
        lines.append(f"| {arm} | " + " | ".join(
            f"{point:+.2f} [{low:+.2f}, {high:+.2f}]" for point, low, high in values) + " |")
    lines.extend(["", "95% descriptive intervals: 10,000 paired whole-task bootstrap draws, seed 42061. "
                  "Only two reducer families, with two or three repetitions per task. Do not extrapolate to "
                  "all coding or compare against the incomplete Codex study. Reported token counts include cache "
                  "hits once; missing usage is not priced. Tool, repair and verification times can overlap.",
                  "", "## Task breakdown", "", "P = verified, F = failed; included repetitions in order.", "",
                  "| Task | Scenario | Standalone | Original | Improved |", "|---|---|---|---|---|"])
    for task in sorted({t for t, _, _ in PLAN}, key=lambda t: t.name):
        outcomes = ["".join("P" if r["passed"] else "F" for r in rows
                            if r["task"] == task.name and r["arm"] == a) for a in ARMS]
        lines.append(f"| {task.name} | {task.scenario} | " + " | ".join(outcomes) + " |")
    for arm in ARMS:
        problems = Counter()
        for row in rows:
            if row["arm"] == arm:
                problems.update({"behavior" if reason.startswith("hidden-") else reason for reason in row["failures"]})
        lines.append(f"\n{arm}: " + (", ".join(f"{k} {n}" for k, n in sorted(problems.items())) or "no failures") + ".")
    return "\n".join(lines) + "\n"


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("checkpoint", nargs="?", type=Path, default=STATE)
    args = parser.parse_args()
    print(report(json.loads(args.checkpoint.read_bytes())))
