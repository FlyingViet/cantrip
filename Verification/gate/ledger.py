"""Verification/ledger/: which bug is covered by which obligation, and what is still open.

One file per obligation, entry, unresolved failure and retired ID (`lists.py`).
The ledger fails closed. Every obligation it names must have run and passed in this very gate
run, a fixed bug must keep at least one obligation that executes real code, a probe of an open
gap must still fail, and nothing present at the last commit may vanish without a `retired`
record.
"""

from __future__ import annotations

import copy
import io
import subprocess
import tarfile
import tempfile
from pathlib import Path
from typing import Dict, List, Optional, Sequence

from . import SCHEMA, SUPPORT_TIERS, TIERS, lists
from .model import Control, Result

LEDGER = lists.LEDGER
EXERCISES = ("real-code", "model", "fixture", "source-text", "suite", "ledger")
STATUSES = ("fixed", "unresolved")
KINDS = ("failed check", "missing proof", "external wait", "open gap")


def load(root: Path) -> dict:
    """The whole ledger. Raises ValueError when any file of it is damaged."""
    ledger = lists.parse((root / LEDGER / "about.json").read_text(encoding="utf-8"))
    ledger["obligations"] = {o["id"]: {k: v for k, v in o.items() if k != "id"} for o in lists.read(root, f"{LEDGER}/obligations")}
    ledger["entries"] = lists.read(root, f"{LEDGER}/entries")
    ledger["unresolved_failures"] = lists.read(root, f"{LEDGER}/unresolved")
    ledger["retired"] = lists.read(root, f"{LEDGER}/retired")
    return ledger


def committed(root: Path) -> Optional[dict]:
    """The ledger at HEAD, to notice coverage that an uncommitted edit removed."""
    def git(*argv: str) -> Optional[bytes]:
        out = subprocess.run(["git", *argv], cwd=str(root), capture_output=True, timeout=20)
        return out.stdout if out.returncode == 0 else None

    try:
        archive = git("archive", "--format=tar", "HEAD", LEDGER)
        if archive is None:
            # Until 2026-12-29 it was one file.
            old = git("show", f"HEAD:{lists.OLD_LEDGER}")
            return lists.parse(old.decode()) if old else None
        with tempfile.TemporaryDirectory() as folder, tarfile.open(fileobj=io.BytesIO(archive)) as tar:
            for member in tar:
                if member.isfile():
                    path = Path(folder) / member.name
                    path.parent.mkdir(parents=True, exist_ok=True)
                    path.write_bytes(tar.extractfile(member).read())
            return load(Path(folder))
    except (OSError, ValueError, tarfile.TarError, subprocess.TimeoutExpired):
        return None


def validate(ledger: dict, results: Dict[str, Result], previous: Optional[dict] = None) -> List[str]:
    problems: List[str] = []
    if ledger.get("schema") != SCHEMA:
        return [f"ledger schema is {ledger.get('schema')!r}, this gate reads {SCHEMA}"]
    registry = ledger.get("obligations") or {}
    entries = ledger.get("entries") or []
    unresolved = ledger.get("unresolved_failures") or []
    retired = {r.get("id") for r in ledger.get("retired") or [] if r.get("reason")}

    for oid, spec in registry.items():
        if spec.get("tier") not in TIERS + SUPPORT_TIERS:
            problems.append(f"{oid}: unknown tier {spec.get('tier')!r}")
        if spec.get("exercises") not in EXERCISES:
            problems.append(f"{oid}: `exercises` must be one of {', '.join(EXERCISES)}")
        result = results.get(oid)
        if result is None:
            problems.append(f"{oid}: in the ledger but did not run (coverage lost)")
            continue
        if result.tier != spec.get("tier"):
            problems.append(f"{oid}: ledger says {spec.get('tier')}, the gate ran it as {result.tier}")
        if spec.get("probe"):
            if not result.probe:
                problems.append(f"{oid}: the ledger calls it a probe, the gate does not")
            elif result.passed:
                problems.append(f"{oid}: this probe of an open gap now passes. Remove its unresolved_failures "
                                f"item and make it a normal obligation with a negative control")
            if not any(item.get("probe") == oid for item in unresolved):
                problems.append(f"{oid}: a probe needs an unresolved_failures item that names it")
            continue
        if result.probe:
            problems.append(f"{oid}: the gate ran it as a probe, the ledger does not mark it")
        if not result.passed:
            problems.append(f"{oid}: FAILED: {result.detail}")
        elif result.control is not None and not result.control.caught:
            problems.append(f"{oid}: negative control not caught ({result.control.description}): {result.control.detail}")
        if result.control is None and spec.get("tier") in TIERS + ("RECORDED SUITE",) and not spec.get("folded"):
            problems.append(f"{oid}: a {spec.get('tier')} obligation needs a negative control")
    for oid in results:
        if oid not in registry:
            problems.append(f"{oid}: ran but is not in the ledger")

    seen = set()
    for entry in entries:
        eid = entry.get("id", "?")
        if eid in seen:
            problems.append(f"entry {eid}: listed twice")
        seen.add(eid)
        named = entry.get("obligations") or []
        if entry.get("status") not in STATUSES:
            problems.append(f"entry {eid}: status must be one of {', '.join(STATUSES)}")
        if not named:
            problems.append(f"entry {eid}: has no obligation")
        for oid in named:
            if oid not in registry:
                problems.append(f"entry {eid}: names unknown obligation {oid}")
        real = [o for o in named if registry.get(o, {}).get("exercises") == "real-code" and not registry[o].get("probe")]
        controlled = [o for o in named if results.get(o) is not None and results[o].control is not None]
        if entry.get("status") == "fixed":
            if not real:
                problems.append(f"entry {eid}: marked fixed without an obligation that executes real code")
            if not controlled:
                problems.append(f"entry {eid}: marked fixed without an obligation that has a negative control")
        elif not any(item.get("entry") == eid for item in unresolved):
            problems.append(f"entry {eid}: unresolved, but no unresolved_failures item gives its evidence")
        if not (entry.get("install") or {}).get("evidence"):
            problems.append(f"entry {eid}: `install.evidence` is missing")

    seen = set()
    for item in unresolved:
        uid = item.get("id", "?")
        if uid in seen:
            problems.append(f"unresolved {uid}: listed twice")
        seen.add(uid)
        if item.get("kind") not in KINDS:
            problems.append(f"unresolved {uid}: kind must be one of {', '.join(KINDS)}")
        for field in ("summary", "evidence", "closes_when"):
            if not str(item.get(field) or "").strip():
                problems.append(f"unresolved {uid}: `{field}` is missing")
        if item.get("entry") and item["entry"] not in {e.get("id") for e in entries}:
            problems.append(f"unresolved {uid}: names unknown entry {item['entry']}")
        if item.get("probe") and not registry.get(item["probe"], {}).get("probe"):
            problems.append(f"unresolved {uid}: {item['probe']} is not a probe obligation")

    if previous and previous.get("schema") == SCHEMA:
        for oid in previous.get("obligations") or {}:
            if oid not in registry and oid not in retired:
                problems.append(f"{oid}: was in the committed ledger and is gone; restore it or add it to `retired` with a reason")
        current = {e.get("id"): e for e in entries}
        for old in previous.get("entries") or []:
            eid = old.get("id")
            if eid not in current:
                if eid not in retired:
                    problems.append(f"entry {eid}: was in the committed ledger and is gone")
                continue
            for oid in old.get("obligations") or []:
                if oid not in (current[eid].get("obligations") or []) and oid not in retired:
                    problems.append(f"entry {eid}: lost obligation {oid} since the last commit")
    return problems


def coverage_result(ledger: dict, results: Dict[str, Result], previous: Optional[dict], damaged: Sequence[str] = ()) -> Result:
    """The ledger's own obligation. Its negative control is a copy of the ledger in which one
    fixed entry has lost every obligation that executes real code."""
    # This obligation is in the registry too; it stands in for itself while the rest is checked.
    results = dict(results)
    results["ledger-coverage"] = Result("ledger-coverage", "GOVERNANCE", True, "", Control("", True))
    problems = list(damaged) + validate(ledger, results, previous)
    registry = ledger.get("obligations") or {}
    weakened = copy.deepcopy(ledger)
    control = Control("a fixed entry stripped of its real-code obligations", False, "the ledger has no fixed entry")
    for entry in weakened.get("entries") or []:
        if entry.get("status") == "fixed":
            entry["obligations"] = [o for o in entry.get("obligations") or []
                                    if registry.get(o, {}).get("exercises") != "real-code"]
            caught = [p for p in validate(weakened, results, ledger) if p.startswith(f"entry {entry['id']}:")]
            control = Control(f"entry {entry['id']} stripped of its real-code obligations", bool(caught),
                              "; ".join(caught[:2]) if caught else "the weakened ledger was accepted")
            break
    entries = ledger.get("entries") or []
    detail = (f"{len(registry)} obligations and {len(entries)} entries accounted for, "
              f"{len(ledger.get('unresolved_failures') or [])} unresolved failures listed")
    return Result("ledger-coverage", "GOVERNANCE", not problems,
                  detail if not problems else f"{len(problems)} problems: " + " | ".join(problems[:6]),
                  control, extra={"problems": problems})


def _mark(result: Optional[Result], spec: dict) -> str:
    if result is None:
        return "NOT RUN"
    if spec.get("probe"):
        return "open (probe fails, as recorded)" if not result.passed else "PROBE PASSES"
    return "pass" if result.ok else "FAIL"


def render(ledger: dict, results: Dict[str, Result], referenced: List[dict]) -> str:
    registry = ledger.get("obligations") or {}
    lines = ["Verification ledger", "", ledger.get("scope", ""), ""]
    for entry in ledger.get("entries") or []:
        refs = entry.get("refs") or {}
        ref = ", ".join((refs.get("handoffs") or []) + (refs.get("commits") or []))
        install = entry.get("install") or {}
        lines.append(f"[{entry.get('status', '?').upper()}] {entry.get('id')}: {entry.get('title')}")
        lines.append(f"    refs: {ref or 'none'}   host: {install.get('host', '?')}   clients: {install.get('clients', '?')}")
        lines.append(f"    install evidence: {install.get('evidence', '')}")
        for oid in entry.get("obligations") or []:
            spec, result = registry.get(oid, {}), results.get(oid)
            lines.append(f"    - {oid} [{spec.get('tier', '?')}, {spec.get('exercises', '?')}] {_mark(result, spec)}")
            if result is not None:
                lines.append(f"        {result.detail}")
                if result.control is not None:
                    lines.append(f"        negative control ({result.control.description}): "
                                 f"{'caught' if result.control.caught else 'NOT CAUGHT'}: {result.control.detail}")
        lines.append("")
    lines.append("unresolved_failures")
    for item in ledger.get("unresolved_failures") or []:
        lines.append(f"  - {item.get('id')} [{item.get('kind')}] entry: {item.get('entry', 'none')}")
        lines.append(f"      {item.get('summary')}")
        lines.append(f"      evidence: {item.get('evidence')}")
        probe = results.get(item.get("probe") or "")
        if probe is not None:
            lines.append(f"      probe {probe.id}: {'still open' if not probe.passed else 'NOW PASSES'}: {probe.detail}")
            if probe.counterexample:
                lines.append(f"      example: {probe.counterexample}")
        lines.append(f"      closes when: {item.get('closes_when')}")
    lines.append("")
    in_entries = {o for e in ledger.get("entries") or [] for o in e.get("obligations") or []}
    lines.append("other obligations (folded-in checks and the gate's own)")
    for oid, spec in registry.items():
        if oid not in in_entries and not spec.get("probe"):
            result = results.get(oid)
            lines.append(f"  - {oid} [{spec.get('tier')}] {_mark(result, spec)}: {result.detail if result else spec.get('summary')}")
    lines.append("")
    lines.append("referenced suites (run by --full; not required for the stamp)")
    for suite in referenced:
        lines.append(f"  - {suite['name']}: {suite['title']}: {suite['state']}")
    lines.append("")
    lines.append("unverified assumptions")
    for text in ledger.get("assumptions") or []:
        lines.append(f"  - {text}")
    return "\n".join(lines)
