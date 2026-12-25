#!/usr/bin/env python3
"""The backend contract (`Specs/turn-events/backend-contract.v1.json`) for `make check` and CI.

* `static_problems`: the contract, every backend's recorded cases and the capability table belong
  together. Pure Python, so it runs everywhere, Linux CI included.
* `run_suite`: replays the cases through the real Swift adapters (BackendContractXCTests). Needs
  macOS. A pass is remembered for the exact files it depends on; a failure never is.

    python3 Scripts/backend_contract.py            # both, always replaying (make test-backend-contract)
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path
from typing import List, Tuple

GUIDE = "BACKEND-ONBOARDING.md"
CONTRACT = "Specs/turn-events/backend-contract.v1.json"
CAPABILITIES = "Specs/turn-events/capabilities.v1.json"
FIXTURES = "Specs/turn-events/fixtures/backends"
SUITE = "Tests/DuplexVoiceTests/BackendContractXCTests.swift"
SETTINGS = "Sources/Cantrip/Settings.swift"
SOURCE_KINDS = {"recorded", "schema", "repo", "documented"}
# What the replay runs through. The verification gate replays on every source change regardless.
INPUTS = (
    "Specs/turn-events", "Sources/Cantrip/Backends", SUITE, SETTINGS, "Package.swift", "Package.resolved",
    "Sources/Cantrip/AgentPolicy.swift", "Sources/Cantrip/AgentPolicyGate.swift", "Sources/Cantrip/BackendLimits.swift",
    "Sources/Cantrip/CantripPaths.swift", "Sources/Cantrip/CodexUsage.swift", "Sources/Cantrip/CommitAttribution.swift",
    "Sources/Cantrip/CopilotUsage.swift", "Sources/Cantrip/OutboundMessageCommand.swift", "Sources/Cantrip/RemoteGeneratedImages.swift", "Sources/Cantrip/ToolLocator.swift",
    "Sources/Cantrip/Session/ChatSessionPrivacyAndContext.swift", "Scripts/backend_contract.py",
)


def _load(path: Path) -> dict:
    value = json.loads(path.read_text(encoding="utf-8"))
    if not isinstance(value, dict):
        raise ValueError("not a JSON object")
    return value


def static_problems(root: Path) -> List[Tuple[str, str]]:
    """(file, problem) for every way the contract's files don't add up."""
    try:
        contract = _load(root / CONTRACT)
        table = _load(root / CAPABILITIES).get("backendContract") or {}
    except (OSError, ValueError) as error:
        return [(CONTRACT, f"The backend contract or capability table can't be read: {error}")]
    out: List[Tuple[str, str]] = []
    items, cases = contract.get("items") or {}, contract.get("cases") or []
    ids = [case.get("id") for case in cases]
    if not items or set(items) != {case.get("item") for case in cases}:
        out.append((CONTRACT, "Every item needs a case, and every case an item of the contract."))
    if len(set(ids)) != len(ids):
        out.append((CONTRACT, "Two cases have the same ID."))
    droppable = {case.get("item") for case in cases if case.get("whenUnsupported")}

    backends, excused = table.get("backends") or {}, table.get("notCovered") or {}
    try:
        kinds = re.search(r"enum BackendKind\b[^{]*\{(.*?)\n\}", (root / SETTINGS).read_text(encoding="utf-8"), re.S)
        known = set(re.findall(r'case \w+ = "([^"]+)"', kinds.group(1))) if kinds else set()
    except OSError:
        known = set()
    if not known or set(backends) | set(excused) != known or set(backends) & set(excused):
        out.append((CAPABILITIES, f"`backendContract` must name each backend once, in `backends` or `notCovered`: Swift has {sorted(known)}, "
                                  f"the table has {sorted(backends)} and {sorted(excused)}."))
    out += [(CAPABILITIES, f"`backendContract.notCovered` gives no reason for {name}.") for name, why in excused.items() if not str(why).strip()]

    replays = {}
    for path in sorted((root / FIXTURES).glob("*.json")):
        relative = f"{FIXTURES}/{path.name}"
        try:
            fixture = _load(path)
        except (OSError, ValueError) as error:
            out.append((relative, f"Not valid JSON: {error}"))
            continue
        replays[fixture.get("backend")] = relative
        recorded = fixture.get("cases") or {}
        missing, extra = sorted(set(ids) - set(recorded)), sorted(set(recorded) - set(ids))
        if missing:
            out.append((relative, f"No recorded case for {', '.join(missing)}."))
        if extra:
            out.append((relative, f"The contract has no case {', '.join(extra)}."))
        for case, entry in recorded.items():
            if not entry.get("wire"):
                out.append((relative, f"{case} has an empty wire."))
            if entry.get("source") not in SOURCE_KINDS or entry.get("source") not in (fixture.get("sources") or {}):
                out.append((relative, f"{case} doesn't say where its wire comes from (`source`, described in `sources`)."))
    if set(replays) != set(backends):
        out.append((FIXTURES, f"Fixtures exist for {sorted(map(str, replays))}; the table declares {sorted(backends)}."))
    for name, row in backends.items():
        for item in items:
            value = row.get(item)
            if value is True:
                continue
            if not isinstance(value, str) or not value.strip():
                out.append((CAPABILITIES, f"{name} doesn't declare `{item}`: true, or the reason it can't."))
            elif item not in droppable:
                out.append((CAPABILITIES, f"{name} leaves out `{item}`, which every backend must support."))
    return out + _guide_problems(root, items, backends)


def _guide_problems(root: Path, items: dict, backends: dict) -> List[Tuple[str, str]]:
    """The guide's table must say what the capability table declares."""
    guide = root / GUIDE
    if not guide.exists():
        return []
    block = re.search(r"<!-- backend-contract-table -->(.*?)<!-- /backend-contract-table -->", guide.read_text(encoding="utf-8"), re.S)
    rows = [[cell.strip() for cell in line.strip("| ").split("|")] for line in (block.group(1) if block else "").strip().splitlines()]
    if len(rows) < 3 or set(rows[0][1:]) != set(backends):
        return [(GUIDE, "Section 7 has no contract table for the declared backends.")]
    shown = {(row[0], name): cell for row in rows[2:] for name, cell in zip(rows[0][1:], row[1:])}
    wanted = {(item, name): "pass" if row.get(item) is True else "unsupported" for name, row in backends.items() for item in items}
    wrong = sorted(f"{name} {item}" for item, name in set(shown) ^ set(wanted) | {key for key in set(shown) & set(wanted) if shown[key] != wanted[key]})
    return [(GUIDE, f"Section 7's contract table is out of date: {', '.join(wrong)}. Copy it from `make test-backend-contract`.")] if wrong else []


def fingerprint(root: Path) -> str:
    digest = hashlib.sha256()
    for name in INPUTS:
        path = root / name
        files = sorted(p for p in path.rglob("*") if p.is_file() and "__pycache__" not in p.parts) if path.is_dir() else [path]
        for file in files:
            digest.update(str(file.relative_to(root)).encode() + b"\0")
            digest.update(file.read_bytes() if file.exists() else b"missing")
            digest.update(b"\0")
    return digest.hexdigest()


def cache_file(root: Path) -> Path:
    base = os.environ.get("CANTRIP_BACKEND_CONTRACT_CACHE") or os.path.expanduser("~/.cache/Cantrip/backend-contract")
    return Path(base) / f"{fingerprint(root)}.txt"


def read_report(output: str) -> Tuple[List[str], str, List[str]]:
    """The suite's own table, summary line and failure lines."""
    lines = output.splitlines()
    table = [line for line in lines if re.match(r"\|( Item |---|(?: \w+ \|))", line)]
    summary = next((line for line in lines if re.match(r"BACKEND CONTRACT (PASS|FAILED) cases: ", line)), "")
    return table, summary, [line for line in lines if line.startswith("BACKEND CONTRACT FAIL ")]


def run_suite(root: Path, use_cache: bool = True) -> Tuple[bool, List[str], str, List[str]]:
    """(passed, table, summary line, failure lines) from the Swift suite."""
    cached = cache_file(root)
    if use_cache and cached.exists():
        table, summary, _ = read_report(cached.read_text(encoding="utf-8"))
        if summary.startswith("BACKEND CONTRACT PASS"):
            return True, table, summary + " (unchanged since this pass)", []
    try:
        done = subprocess.run(["swift", "test", "-j", "4", "--filter", "BackendContractXCTests"], cwd=root,
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace", timeout=1500)
        output, status = done.stdout, done.returncode
    except subprocess.TimeoutExpired:
        output, status = "error: the backend contract suite didn't finish in 25 minutes", 124
    table, summary, failures = read_report(output)
    passed = status == 0 and summary.startswith("BACKEND CONTRACT PASS")
    if passed:
        cached.parent.mkdir(parents=True, exist_ok=True)
        cached.write_text("\n".join(table + [summary]) + "\n", encoding="utf-8")
    elif not failures:
        # It didn't get as far as its table: a compile error, a crash, or a failing negative control.
        failures = [line[:300] for line in output.splitlines() if re.search(r"(^|\s)error: ", line) and "SwiftCompile" not in line][:8] \
            or [f"swift test ended with status {status} and no result"]
    return passed, table, summary, failures


def can_run(root: Path) -> bool:
    return sys.platform == "darwin" and shutil.which("swift") is not None and (root / SUITE).exists()


def main() -> int:
    root = Path(__file__).resolve().parents[1]
    problems = [f"{path}: {problem}" for path, problem in static_problems(root)]
    for problem in problems:
        print(problem)
    if not can_run(root):
        print("The Swift replay needs macOS with Swift.")
        return 1
    passed, table, summary, failures = run_suite(root, use_cache=False)
    print("\n".join(table + failures + [summary or "BACKEND CONTRACT FAILED: no result"]))
    return 0 if passed and not problems else 1


if __name__ == "__main__":
    sys.dont_write_bytecode = True
    raise SystemExit(main())
