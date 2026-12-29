"""SOURCE CONTRACT obligations: text that must stay in the live sources.

The weakest tier. A contract pins a line that a stronger obligation relies on (the call order a
trace recorder mirrors, a client-side fix no host test can run), and the ledger never accepts
one as an entry's only coverage. Each has a negative control: the same check on a copy of the
source with the pinned text broken must fail.
"""

from __future__ import annotations

from dataclasses import dataclass
from pathlib import Path
from typing import List, Optional, Tuple

from . import lists
from .model import Control, Result


@dataclass
class Contract:
    id: str
    summary: str
    # (file, snippets that must appear in this order)
    clauses: List[Tuple[str, List[str]]]
    # (file, text to replace, replacement): the deliberately broken source
    mutation: Tuple[str, str, str]


def _squash(text: str) -> str:
    return " ".join(text.split())


def missing_snippets(text: str, snippets: List[str]) -> List[str]:
    flat = _squash(text)
    at, missing = 0, []
    for snippet in snippets:
        found = flat.find(_squash(snippet), at)
        if found < 0:
            missing.append(snippet)
        else:
            at = found + 1
    return missing


def load(root: Path) -> List[Contract]:
    """Verification/checks/contracts/, one file each."""
    return [Contract(c["id"], c["summary"], [(x["file"], x["snippets"]) for x in c["clauses"]],
                     (c["mutation"]["file"], c["mutation"]["old"], c["mutation"]["new"]))
            for c in lists.read(root, f"{lists.CHECKS}/contracts")]


def run_all(root: Path, listed: Optional[List[Contract]] = None) -> List[Result]:
    results = []
    for contract in load(root) if listed is None else listed:
        texts, problems = {}, []
        for rel, snippets in contract.clauses:
            try:
                texts[rel] = (root / rel).read_text()
            except OSError:
                problems.append(f"{rel}: file missing")
                continue
            for snippet in missing_snippets(texts[rel], snippets):
                problems.append(f"{rel}: missing or out of order: {snippet}")
        rel, old, new = contract.mutation
        control = Control(f"{rel} with `{old.strip()}` broken", False, "the source has no such text to break")
        if rel in texts and old in texts[rel]:
            broken = texts[rel].replace(old, new)
            snippets = next(s for r, s in contract.clauses if r == rel)
            lost = missing_snippets(broken, snippets)
            control = Control(control.description, bool(lost),
                              f"contract fails on the broken source ({len(lost)} clause lost)" if lost
                              else "contract still passes on the broken source")
        results.append(Result(
            contract.id, "SOURCE CONTRACT", not problems,
            contract.summary if not problems else "; ".join(problems), control,
        ))
    return results
