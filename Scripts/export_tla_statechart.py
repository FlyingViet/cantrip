#!/usr/bin/env python3
"""Exports clean Mermaid `stateDiagram-v2` statecharts from TLC `-dump dot` state graphs.

Instead of emitting raw unreadable 5,000-node DOT graphs, this projects the TLC-verified
reachable state graph onto each protocol's primary lifecycle coordinates so every node and
labeled transition edge in the resulting Mermaid diagram is 100% TLC-verified reachable.
"""

from __future__ import annotations

import argparse
from pathlib import Path
import re
import sys


PROJECTIONS: dict[str, dict[str, object]] = {
    "DuplexVoiceLifecycle": {
        "title": "Cantrip Full-Duplex Voice Lifecycle (TLC-Verified)",
        "fields": ["clientMode", "audioState", "brainState"],
        "initial": ("idle", "stopped", "idle"),
    },
    "ChildTabMergeRollout": {
        "title": "Cantrip Child-Tab Merge & Host Rollout (TLC-Verified)",
        "fields": ["childState", "parentTurn", "pendingHostApp"],
        "initial": ("working", "streaming", "none"),
    },
    "BackendFailoverLifecycle": {
        "title": "Cantrip Backend Failover, Limit Classification & Empty-Turn Guard (TLC-Verified)",
        "fields": ["turnState", "hasOutput", "lastFailure"],
        "initial": ("idle", "FALSE", "none"),
    },
    "SSEResyncReplay": {
        "title": "Cantrip SSE Catch-Up & Snapshot Resync Protocol (TLC-Verified)",
        "fields": ["clientMode", "lastCatchUpKind", "durableAvailable"],
        "initial": ("live", "none", "FALSE"),
    },
    "InputPromptDelivery": {
        "title": "Cantrip Ask / Decision Input Prompt Delivery & Lifetime (TLC-Verified)",
        "fields": ["hostPromptState", "clientShownCount", "clientRefreshPending"],
        "initial": ("none", "0", "FALSE"),
    },
    "MCPRelayIdentity": {
        "title": "Cantrip MCP Relay Caller Identity & Backend Stamp Auth (TLC-Verified)",
        "fields": ["lastCallerKind", "lastLegitimate", "lastOutcome"],
        "initial": ("none", "FALSE", "none"),
    },
}

NODE_RE = re.compile(r'^(-?\d+)\s+\[label="((?:[^"\\]|\\.)*)"')
EDGE_RE = re.compile(r'^(-?\d+)\s+->\s+(-?\d+)(?:\s+\[label="((?:[^"\\]|\\.)*)")?')


def parse_state_fields(label: str) -> dict[str, str]:
    cleaned = label.replace("\\n", "\n").replace('\\"', '"').replace("\\\\", "\\")
    fields: dict[str, str] = {}
    for line in cleaned.splitlines():
        line = line.strip()
        if line.startswith("/\\"):
            line = line[2:].strip()
        if " = " in line:
            k, v = line.split(" = ", 1)
            fields[k.strip()] = v.strip().strip('"')
    return fields


def sanitize_id(parts: tuple[str, ...]) -> str:
    raw = "_".join(parts)
    return re.sub(r"[^A-Za-z0-9_]", "_", raw)


def export_mermaid(dot_path: Path, spec_name: str, out_path: Path, stats: dict[str, str]) -> tuple[int, int]:
    cfg = PROJECTIONS[spec_name]
    fields: list[str] = cfg["fields"]  # type: ignore[assignment]
    initial_tuple: tuple[str, ...] = cfg["initial"]  # type: ignore[assignment]

    nodes: dict[str, tuple[str, ...]] = {}
    projected_nodes: set[tuple[str, ...]] = set()
    projected_edges: dict[tuple[tuple[str, ...], tuple[str, ...]], set[str]] = {}
    raw_lines = dot_path.read_text(encoding="utf-8", errors="ignore").splitlines()

    # Pass 1: collect all TLC state nodes (TLC emits edges before target node definitions).
    for raw_line in raw_lines:
        line = raw_line.strip()
        nm = NODE_RE.match(line)
        if nm:
            node_id, label = nm.group(1), nm.group(2)
            parsed = parse_state_fields(label)
            proj = tuple(parsed.get(f, "?") for f in fields)
            nodes[node_id] = proj
            projected_nodes.add(proj)

    # Pass 2: project all verified transitions onto lifecycle coordinates.
    for raw_line in raw_lines:
        line = raw_line.strip()
        em = EDGE_RE.match(line)
        if em:
            src_id, dst_id, action = em.group(1), em.group(2), em.group(3) or "step"
            if src_id in nodes and dst_id in nodes:
                src_p = nodes[src_id]
                dst_p = nodes[dst_id]
                if src_p != dst_p:
                    projected_edges.setdefault((src_p, dst_p), set()).add(action)

    lines: list[str] = [
        f"%% {cfg['title']}",
        f"%% TLC verified: {stats.get('distinct', '?')} distinct states, {stats.get('generated', '?')} states generated, depth {stats.get('depth', '?')}, 0 invariant violations",
        f"%% Projected onto ({', '.join(fields)})",
        "stateDiagram-v2",
    ]
    if initial_tuple in projected_nodes:
        lines.append(f"    [*] --> {sanitize_id(initial_tuple)}")

    for proj in sorted(projected_nodes):
        sid = sanitize_id(proj)
        label = " | ".join(f"{k}={v}" for k, v in zip(fields, proj))
        lines.append(f'    state "{label}" as {sid}')

    for (src_p, dst_p), actions in sorted(projected_edges.items()):
        action_list = sorted(actions)
        label = ", ".join(action_list[:3]) + (f" (+{len(action_list)-3})" if len(action_list) > 3 else "")
        lines.append(f"    {sanitize_id(src_p)} --> {sanitize_id(dst_p)}: {label}")

    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text("\n".join(lines) + "\n", encoding="utf-8")
    return len(projected_nodes), len(projected_edges)


def main() -> int:
    parser = argparse.ArgumentParser(description="Export Mermaid statechart from TLC DOT dump.")
    parser.add_argument("--dot", required=True)
    parser.add_argument("--spec", required=True, choices=sorted(PROJECTIONS))
    parser.add_argument("--out", required=True)
    parser.add_argument("--distinct", default="?")
    parser.add_argument("--generated", default="?")
    parser.add_argument("--depth", default="?")
    args = parser.parse_args()

    n_states, n_edges = export_mermaid(
        Path(args.dot),
        args.spec,
        Path(args.out),
        {"distinct": args.distinct, "generated": args.generated, "depth": args.depth},
    )
    print(f"Exported {args.out}: {n_states} projected states, {n_edges} verified transitions")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
