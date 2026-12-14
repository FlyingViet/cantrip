"""Regenerate a scoreboard from an atomic coding pilot checkpoint. No model calls."""

import argparse
import json
import math
import random
import statistics
from collections import Counter
from pathlib import Path

from cases import suite


ARMS = ("native", "cantrip")
CASES = list(suite())


def percentile(data, percent):
    # Nearest rank, so a 150s timeout remains visible in the tail.
    return sorted(data)[math.ceil(len(data) * percent / 100) - 1]


def interval(values):
    rng = random.Random(771)
    means = [statistics.fmean(rng.choices(values, k=len(values))) for _ in range(10000)]
    return percentile(means, 2.5), percentile(means, 97.5)


def throughput_interval(pairs):
    # Resample the ratio of totals, not the mean of per-attempt speeds.
    groups = {}
    for native, cantrip in pairs:
        totals = groups.setdefault(native["task"], [0, 0, 0, 0])
        totals[0] += native["passed"]
        totals[1] += native["ms"]
        totals[2] += cantrip["passed"]
        totals[3] += cantrip["ms"]
    blocks = list(groups.values())

    def difference(sample):
        a, ms_a, b, ms_b = map(sum, zip(*sample))
        return 3_600_000 * (b / ms_b - a / ms_a)

    rng = random.Random(771)
    draws = [difference(rng.choices(blocks, k=len(blocks))) for _ in range(10000)]
    return difference(blocks), percentile(draws, 2.5), percentile(draws, 97.5)


def total(rows, key):
    known = [r[key] for r in rows if r.get(key) is not None]
    if not known:
        return "N/A"
    return f"{sum(known):,}" + (f" ({len(known)}/{len(rows)})" if len(known) < len(rows) else "")


def ratio(part, whole):
    return f"{part}/{whole} ({100*part/whole:.1f}%)" if whole else "N/A"


def metrics(rows):
    solved = [r for r in rows if r["passed"]]
    first = [r for r in rows if r["trial"] == 1]
    times = [r["ms"] / 1000 for r in rows]
    counts = Counter(r["task"] for r in rows)
    wins = Counter(r["task"] for r in solved)
    triples = [wins[k] for k, count in counts.items() if count == 3]
    tokens = [r["input"] + r["output"] for r in rows if "input" in r and "output" in r]
    return {
        "First independent trial": ratio(sum(r["passed"] for r in first), len(first)),
        "Verified, all attempts": ratio(len(solved), len(rows)),
        "Verified without a repair turn": ratio(sum(r.get("retries") == 0 for r in solved), len(rows)),
        "Consistent (3/3)": ratio(triples.count(3), len(triples)),
        "Mixed (1–2/3) / never (0/3)": f"{sum(0 < n < 3 for n in triples)} / {triples.count(0)}",
        "Wall time p50 / p95, s": f"{percentile(times,50):.2f} / {percentile(times,95):.2f}" if times else "N/A",
        "Total agent wall time, s": f"{sum(times):.2f}",
        "Verified per agent-hour": f"{3600*len(solved)/sum(times):.2f}" if sum(times) else "N/A",
        "Input tokens (incl. cache)": total(rows, "input"),
        "Cached input tokens": total(rows, "cached"),
        "Output tokens": total(rows, "output"),
        "Verified per million total tokens": (
            f"{1_000_000*len(solved)/sum(tokens):.2f}" if len(tokens) == len(rows) and sum(tokens) else "N/A"),
        "Model tool items": total(rows, "tools"),
        "Host checks (pass / fail / blocked)": " / ".join(
            str(sum(r.get("gates", []).count(state) for r in rows)) for state in ("passed", "failed", "blocked")),
        "Repair turns": total(rows, "retries"),
        "Human interventions": total(rows, "interventions"),
        "Explicit false DONE": sum(r.get("claimed", False) and not r["passed"] for r in rows),
        "Regression probes failed": sum(any(f.startswith("regression") for f in r["failures"]) for r in rows),
        "Out-of-scope changes": sum("scope" in r["failures"] for r in rows),
        "Observed approval violations": sum("approval" in r["failures"] for r in rows),
        "Timeouts": sum(r["status"] == "timeout" for r in rows),
        "Billed USD / USD per verified task": "Unavailable",
    }


def findings(pairs):
    native, cantrip = zip(*pairs)
    difference = sum(y["passed"] - x["passed"] for x, y in pairs)
    elapsed = [sum(r["ms"] for r in group) for group in (native, cantrip)]
    checks = [r for r in cantrip if r.get("gates", [])[-1:] == ["passed"]]
    missed = [r for r in checks if not r["passed"]]
    repaired = [r for r in cantrip if r.get("retries")]
    lines = ["## Interpretation and next experiments", "",
             f"Cantrip minus native: {difference:+d} verified attempts, "
             f"{100*(elapsed[1]/elapsed[0]-1):+.1f}% aggregate agent time."]
    if repaired:
        lines.append(f"{sum(r['passed'] for r in repaired)}/{len(repaired)} attempts with a host repair passed.")
    else:
        lines.append("No automatic repair ran, so these observations do not measure repair effectiveness.")
    if all("input" in r and "output" in r for r in (*native, *cantrip)):
        totals = [sum(r["input"] + r["output"] for r in group) for group in (native, cantrip)]
        if totals[0]:
            lines.append(f"Total token change: {100*(totals[1]/totals[0]-1):+.1f}% including cache hits.")
    lines += [""]
    if missed:
        examples = ", ".join(sorted({r["task"] for r in missed}))
        lines.append(f"- {len(missed)}/{len(checks)} green host checks missed a failed final grade "
                     f"({examples}). Broaden public checks with independent boundary and artifact tests; "
                     "keep the actual held-out inputs private.")
    if any(r.get("claimed") and not r["passed"] for r in cantrip):
        lines.append("- Require verification evidence before showing a completed state; a final DONE "
                     "marker did not reliably predict acceptance.")
    if elapsed[1] > elapsed[0]:
        lines.append("- Instrument app-server startup and gate duration separately before optimizing "
                     "the measured wall-time overhead; this comparison cannot attribute it to either.")
    if all(r["passed"] for r in (*native, *cantrip)):
        lines.append("- Both arms hit the success ceiling. Add harder multi-step failures before "
                     "using this pilot to decide which harness solves more work.")
    if not repaired:
        lines.append("- Add an independently seeded public-gate failure stratum to test recovery; "
                     "the mostly single-function tasks cannot establish the value of automatic retries.")
    lines.append("- For attribution, rerun with only the host gate toggled, keeping the app-server "
                 "transport and guidance identical. Do not change default routing on this pilot alone.")
    return lines


def scoreboard(state):
    rows = state["rows"]
    config = state["config"]
    keys = [(r["task"], r["trial"], r["arm"]) for r in rows]
    expected = {(c.name, t, a) for c in CASES for t in (1, 2, 3) for a in ARMS}
    if len(keys) != len(set(keys)) or set(keys) - expected:
        raise ValueError("Duplicate or invalid scored task/trial/arm")
    if ["/".join(map(str, key)) for key in keys] != config["order"][:len(keys)]:
        raise ValueError("Checkpoint does not follow pinned order")
    if any(r["passed"] != (not r["failures"]) or r["ms"] <= 0 or
           (r["passed"] and (r["status"] != "complete" or r["interventions"])) for r in rows):
        raise ValueError("Inconsistent result")
    index = dict(zip(keys, rows))
    a, b = (metrics([r for r in rows if r["arm"] == arm]) for arm in ARMS)
    lines = ["# Paired coding pilot", "",
             f"**{len(rows)}/120 scored** · {len(state['smoke'])} unscored smoke attempts · "
             f"{config['codex']} · `{config['model']}` / {config['effort']} · {config['seconds']} s cap.",
             "", "Cantrip uses the isolated app-server backend and production post-turn gates, not the live "
             "desktop or Home delegation stack. See [method and failure analysis](README.md).",
             "", "| Metric | Native Codex | Cantrip + Codex |", "|---|---:|---:|"]
    lines.extend(f"| {label} | {a[label]} | {b[label]} |" for label in a)
    lines += ["", "First trial means round 1, not best-of-three. Times include failed attempts and "
              "Cantrip checks/repairs, not common setup or hidden grading. Parentheses after a token/tool "
              "count indicate partial coverage. Cached tokens are not added twice. Subscription billing "
              "was not reported; tokens are not dollars.", "", "## Paired results", "",
              "Each triplet is in trial order: P = verified, F = failed, – = missing. "
              "Δ is Cantrip minus native for matched trials.", "",
              "| Task | Area | Native | Cantrip | Δ solves | Δ mean s | Δ mean tokens |",
              "|---|---|---|---|---:|---:|---:|"]
    pairs = []
    by_task = []
    for case in CASES:
        group = [[index.get((case.name, t, arm)) for t in (1, 2, 3)] for arm in ARMS]
        flags = ["".join("–" if not r else "P" if r["passed"] else "F" for r in rr) for rr in group]
        matched = [(x, y) for x, y in zip(*group) if x and y]
        pairs.extend(matched)
        delta = sum(y["passed"] - x["passed"] for x, y in matched)
        wall = sum(y["ms"] - x["ms"] for x, y in matched)
        if len(matched) == 3:
            by_task.append((100*delta/3, wall/3000))
        times = f"{wall/1000/len(matched):+.2f}" if matched else "–"
        tokens = "–"
        if matched and all("input" in r and "output" in r for pair in matched for r in pair):
            tokens = f"{statistics.fmean(y['input']+y['output']-x['input']-x['output'] for x,y in matched):+.0f}"
        lines.append(f"| {case.name} | {case.area} | {flags[0]} | {flags[1]} | "
                     f"{delta if matched else '–'} | {times} | {tokens} |")
    lines += ["", f"{len(pairs)} matched pairs: "
              f"Cantrip alone passed {sum(y['passed'] and not x['passed'] for x,y in pairs)}, "
              f"native alone passed {sum(x['passed'] and not y['passed'] for x,y in pairs)}, "
              f"both passed {sum(x['passed'] and y['passed'] for x,y in pairs)}, "
              f"both failed {sum(not x['passed'] and not y['passed'] for x,y in pairs)}.", ""]
    if len(by_task) == len(CASES):
        delta, lo, hi = throughput_interval(pairs)
        lines.append(f"- Verified per agent-hour Δ {delta:+.2f} (paired task bootstrap 95% interval "
                     f"{lo:+.2f} to {hi:+.2f}).")
        for label, unit, values in zip(("Verified rate", "Mean wall time"), ("pp", "s"), zip(*by_task)):
            lo, hi = interval(values)
            lines.append(f"- {label} Δ {statistics.fmean(values):+.2f} {unit} "
                         f"(paired task bootstrap 95% interval {lo:+.2f} to {hi:+.2f} {unit}).")
        lines += ["", "10,000 resamples of whole tasks (seed 771), keeping both arms and all three rounds together. "
                  "These are descriptive intervals for 20 selected fixtures, not independent evidence from 120 tasks. "
                  "Identical task deltas give a degenerate interval, not certainty. No general superiority claim."]
    else:
        lines += ["**Incomplete:** no inference about the harness effect until all 20 task blocks are complete."]
    lines += ["", "## Failure evidence", ""]
    counts = Counter((r["task"], r["arm"], ", ".join(r["failures"])) for r in rows if not r["passed"])
    for (name, arm, detail), count in sorted(counts.items()):
        lines.append(f"- {name} · {arm} × {count}: {detail}.")
    if not counts:
        lines.append("No failed attempts observed." if rows else "No scored attempts.")
    lines += ["", "`hidden-N` is the one-based private probe in `cases.py`; `work-budget` is a deterministic "
              "line-event limit. `regression` means a previously passing check no longer passed. "
              "False completion counts only an explicit final STATUS: DONE on a failed attempt. "
              "Approval counts cover observed violations, not denied requests. Retries are extra agent turns, "
              "not transport retries or individual failed commands.", ""]
    if len(by_task) == len(CASES):
        lines.extend(findings(pairs) + [""])
    return "\n".join(lines)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("checkpoint", type=Path)
    parser.add_argument("--out", type=Path)
    args = parser.parse_args()
    text = scoreboard(json.loads(args.checkpoint.read_text()))
    if args.out:
        args.out.write_text(text)
    else:
        print(text)
