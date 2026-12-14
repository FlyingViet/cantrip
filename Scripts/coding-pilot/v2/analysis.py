"""Read only an exported checkpoint. No grade, build, subscription check or inference."""

import argparse
import json
import random
import statistics
from collections import Counter, defaultdict
from pathlib import Path

from benchmark import ARMS, STATE, schedule, validate
from report import percentile, ratio, total


def stats(values):
    if not values:
        return "n/a"
    return f"{percentile(values, 50)/1000:.3f} / {percentile(values, 95)/1000:.3f} ({len(values)})"


def missed(row):
    return bool(set(row["preFailures"]) - {"public-gate", "timeout", "steering", "unchecked-action"})


def scoreboard(rows):
    count = sum(r["passed"] for r in rows)
    elapsed = sum(r["ms"] for r in rows) / 1000
    successes = Counter(r["task"] for r in rows if r["passed"])
    initial = [r for r in rows if r["status"] == "complete" and missed(r)]
    repaired = [r for r in rows if r["repairs"]]
    first = [r for r in rows if r["trial"] == 1]
    reported = [r for r in rows if r.get("input") is not None and r.get("output") is not None]
    tokens = sum(r["input"] + r["output"] for r in reported)
    gates = Counter(g for r in rows for g in r["gates"])
    complete = [r for r in rows if r["status"] == "complete"]
    compact = [r["compact"] for r in complete if r.get("compact")]
    values = {
        "Verified": ratio(count, len(rows)),
        "Verified, first repetition": ratio(sum(r["passed"] for r in first), len(first)),
        "All three / mixed / none": " / ".join(str(n) for n in (
            sum(v == 3 for v in successes.values()), sum(0 < v < 3 for v in successes.values()),
            len({r["task"] for r in rows}) - len(successes))),
        "Verified without repair": sum(r["passed"] and not r["repairs"] for r in rows),
        "False DONE / explicit DONE": ratio(sum(r["claimed"] and not r["passed"] for r in rows),
                                             sum(r["claimed"] for r in rows)),
        "Public gate pass / fail / skipped": " / ".join(str(gates[s]) for s in ("passed", "failed", "idle")),
        "Initial bad solutions caught by host": ratio(sum(r["gates"][:1] == ["failed"] for r in initial), len(initial))
        if gates else "no host gate",
        "Initially wrong → verified / repaired": ratio(sum(r["passed"] and missed(r) for r in repaired), len(repaired)),
        "Initially correct → wrong after repair": sum(not missed(r) and not r["passed"] for r in repaired),
        "Repair turns": sum(r["repairs"] for r in rows),
        "Preservation regressions": sum("regression" in r["failures"] for r in rows),
        "Timeouts": len(rows) - len(complete),
        "Agent seconds, including unsuccessful trials": f"{elapsed:,.2f}",
        "Agent seconds per verified": f"{elapsed/count:.2f}" if count else "n/a",
        "Verified per agent-hour": f"{3600*count/elapsed:.2f}" if elapsed else "n/a",
        "Reported tokens per verified": f"{tokens/count:,.0f}" if count and len(reported) == len(rows) else "n/a (partial)",
        "Input incl. cached": total(rows, "input"), "Cached input": total(rows, "cached"),
        "Output": total(rows, "output"), "Tool calls": total(rows, "tools"),
        "Approval requests": total(rows, "requests"), "Human interventions": total(rows, "interventions"),
    }
    for name, key in [("Wall", "ms"), ("Setup / snapshot", "prepareMS"), ("First token", "firstTokenMS"),
                      ("Backend", "backendMS"), ("Tool union", "toolMS"), ("Public verification", "verificationMS"),
                      ("Repair backend", "repairMS")]:
        values[name + " p50 / p95 s (n)"] = stats([r[key] for r in rows if r.get(key) is not None])
    values["Compaction p50 / p95 s (n)"] = stats([s["backendMS"] for s in compact])
    values["Compactions without positive token data"] = sum(s["input"] + s["output"] == 0 for s in compact)
    return values


def paired(rows, base, unit="task", draws=10000):
    blocks = defaultdict(list)
    lookup = {(r["task"], r["trial"], r["arm"]): r for r in rows}
    for r in rows:
        if r["arm"] != "improved":
            continue
        other = lookup[r["task"], r["trial"], base]
        blocks[r["task"].split("-")[0] if unit == "family" else r["task"]].append((r, other))
    totals = []
    for pairs in blocks.values():
        totals.append((len(pairs), sum(a["passed"] for a, _ in pairs), sum(b["passed"] for _, b in pairs),
                       sum(a["ms"] for a, _ in pairs), sum(b["ms"] for _, b in pairs)))
    def estimates(sample):
        n, a, b, am, bm = map(sum, zip(*sample))
        return (100*(a-b)/n, (am-bm)/1000/n, 3600000*(a/am - b/bm))
    point = estimates(totals)
    rng = random.Random(42061)
    samples = [estimates(rng.choices(totals, k=len(totals))) for _ in range(draws)]
    return [(center, percentile(v, 2.5), percentile(v, 97.5)) for center, v in zip(point, zip(*samples))]


def report(state):
    cfg, rows = state["config"], state["rows"]
    validate(state, cfg)
    expected_order = [f"{t.name}/{i}/{a}" for t, i, a in schedule()]
    if cfg["order"] != expected_order or len(set(expected_order)) != 450:
        raise ValueError("Unmatched or invalid study plan")
    counts = Counter(r["arm"] for r in rows)
    lines = ["# Cantrip benchmark V2", "", f"{len(rows)}/450 scored; " +
             ", ".join(f"{arm} {counts[arm]}/150" for arm in ARMS) +
             f". {len(state['infra'])} unscored infrastructure stops. {len(state['smoke'])} excluded smoke runs.", ""]
    if len(rows) != 450 or state.get("pending"):
        return "\n".join(lines + ["Incomplete. No comparative estimates until all matched blocks finish.", ""])
    if len(state["smoke"]) != 3 or not all(r["passed"] for r in state["smoke"]):
        raise ValueError("Missing smoke comparison")
    design = cfg["design"]
    lines += [f"{cfg['model']} / {cfg['effort']}, {cfg['codex']}, {cfg['seconds']} s per attempt. "
              "The same task and repetition were run in all three configurations. No historical scores.", ""]
    for label, group in [("All", rows), ("Untouched holdout", [r for r in rows if design[r["task"]]["holdout"]])]:
        by_arm = [scoreboard([r for r in group if r["arm"] == a]) for a in ARMS]
        lines += [f"## {label}", "", "| Measure | Standalone | Original Cantrip | Improved Cantrip |",
                  "|---|---:|---:|---:|"]
        for metric in by_arm[0]:
            lines.append("| " + " | ".join([metric] + [str(b[metric]) for b in by_arm]) + " |")
        lines += ["", "Improved minus comparator: estimate [95% paired bootstrap interval].", "",
                  "| Comparator / block | Verified pp | Mean seconds | Verified per hour |", "|---|---:|---:|---:|"]
        for arm in ARMS[:2]:
            for unit in ("task", "family"):
                values = paired(group, arm, unit)
                lines.append(f"| {arm} / {unit} | " + " | ".join(
                    f"{x:+.2f} [{lo:+.2f}, {hi:+.2f}]" for x, lo, hi in values) + " |")
        lines.append("")
    lines += ["## Matched failures and variability", "", "P = verified, F = failed, in repetition order.", "",
              "| Task | Scenario | Standalone | Original | Improved | Improved loss vs original |",
              "|---|---|---|---|---|---:|"]
    for task in sorted(design):
        triples = ["".join("P" if r["passed"] else "F" for r in rows if r["task"] == task and r["arm"] == arm)
                   for arm in ARMS]
        regressions = sum(a == "P" and b == "F" for a, b in zip(*triples[1:]))
        lines.append(f"| {task} | {design[task]['scenario']} | " + " | ".join(triples) + f" | {regressions} |")
    for arm in ARMS:
        problems = Counter()
        for r in rows:
            if r["arm"] == arm:
                problems.update(set("behavior" if f.startswith("hidden-") else f for f in r["failures"]))
        lines.append(f"\n{arm}: " + (", ".join(f"{k} {v}" for k, v in sorted(problems.items())) or "no failures") + ".")
    lines += ["", "10,000 paired draws, seed 42061. Family clustering is a sensitivity check for shared reducers; "
              "only two families are held out. Intervals are descriptive, not evidence about all projects. "
              "Token totals omit unreported provider work, notably compaction. Cached input is not added twice. "
              "Phase intervals overlap. Wall includes unsuccessful trials but excludes fixture setup and hidden grading.",
              ""]
    return "\n".join(lines)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("checkpoint", nargs="?", type=Path, default=STATE)
    parser.add_argument("--out", type=Path)
    args = parser.parse_args()
    text = report(json.loads(args.checkpoint.read_text()))
    if args.out:
        args.out.write_text(text)
    else:
        print(text)
