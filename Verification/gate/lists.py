"""The verification lists, one file per entry, so two branches that each add one merge by themselves.

`<folder>/<id>.json` holds one entry whose `id` is the file's name. Git never has two branches in the
same file unless both changed the same entry, and .gitattributes (`-merge`) makes that a conflict even
when they changed different lines of it. Nothing needs setting up per clone or worktree. What git can't
see is checked here, by the gate and by `make check`: an ID used twice, a file that can't be read as its
entry, a file under another name.
"""

from __future__ import annotations

import json
import re
from pathlib import Path
from typing import Dict, List, Optional, Tuple

LEDGER = "Verification/ledger"
CHECKS = "Verification/checks"
MODULES = "Verification/gate/checks"
OLD_LEDGER = "Verification/ledger.json"
NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*")

Text, Texts = str, list
# folder -> (fields it must have, fields it may have), each with its type.
FOLDERS: Dict[str, Tuple[dict, dict]] = {
    f"{LEDGER}/obligations": ({"tier": Text, "exercises": Text, "summary": Text}, {"probe": bool, "folded": bool}),
    f"{LEDGER}/entries": ({"title": Text, "refs": dict, "status": Text, "install": dict, "obligations": Texts}, {}),
    f"{LEDGER}/unresolved": ({"kind": Text, "summary": Text, "evidence": Text, "closes_when": Text}, {"entry": Text, "probe": Text}),
    f"{LEDGER}/retired": ({"reason": Text}, {}),
    f"{CHECKS}/suites": ({"classes": Texts, "what": Text}, {}),
    f"{CHECKS}/contracts": ({"summary": Text, "clauses": list, "mutation": dict}, {}),
    f"{CHECKS}/client-suites": ({"what": Text, "needs": dict}, {}),
}
# Each file of these is one obligation that runs, so an ID may be in only one of them.
RUNS = tuple(f for f in FOLDERS if f.startswith(CHECKS))


def _object(pairs: List[tuple]) -> dict:
    out = dict(pairs)
    if len(out) != len(pairs):
        keys = [k for k, _ in pairs]
        raise ValueError("lists " + ", ".join(sorted({repr(k) for k in keys if keys.count(k) > 1})) + " twice")
    return out


def parse(text: str) -> dict:
    """JSON that names nothing twice (json.loads would keep the last one without a word)."""
    value = json.loads(text, object_pairs_hook=_object)
    if not isinstance(value, dict):
        raise ValueError("isn't one JSON object")
    return value


def _shape(folder: str, entry: dict) -> Optional[str]:
    needs, may = FOLDERS[folder]
    known = dict(needs, **may)
    wrong = [f"has no `{k}`" for k in needs if k not in entry]
    wrong += [f"has an unknown field `{k}`" for k in entry if k != "id" and k not in known]
    wrong += [f"`{k}` isn't a {known[k].__name__}" for k, v in entry.items() if k in known and not isinstance(v, known[k])]
    wrong += [f"`{k}` holds something other than text" for k, v in entry.items()
              if known.get(k) is Texts and k in ("classes", "obligations") and isinstance(v, list) and not all(isinstance(i, str) for i in v)]
    if folder.endswith("/suites") and not wrong and not entry["classes"]:
        wrong.append("`classes` is empty")
    if folder.endswith("/contracts") and not wrong:
        if not all(isinstance(c, dict) and isinstance(c.get("file"), str) and isinstance(c.get("snippets"), list) for c in entry["clauses"]):
            wrong.append("each clause needs `file` and `snippets`")
        if set(entry["mutation"]) != {"file", "old", "new"}:
            wrong.append("`mutation` needs `file`, `old` and `new`")
    return ", ".join(wrong) or None


def scan(root: Path, folder: str) -> Tuple[List[dict], List[str]]:
    """The folder's good entries in ID order, and what is wrong with the rest."""
    entries, problems = [], []
    seen: Dict[str, str] = {}
    try:
        paths = sorted(p for p in (root / folder).iterdir() if p.name != ".DS_Store")
    except OSError as error:
        return [], [f"{folder}: {error.strerror or error}"]
    for path in paths:
        where = f"{folder}/{path.name}"
        if path.suffix != ".json" or not path.is_file() or path.is_symlink() or not NAME.fullmatch(path.stem):
            problems.append(f"{where}: not an entry (<id>.json)")
            continue
        try:
            entry = parse(path.read_text(encoding="utf-8"))
        except (OSError, ValueError) as error:
            problems.append(f"{where}: damaged: {error}")
            continue
        wrong = _shape(folder, entry)
        if entry.get("id") != path.stem:
            wrong = f"its id is {entry.get('id')!r}, not the file's name" + (f"; {wrong}" if wrong else "")
        # Two names a Mac's disk takes for one.
        if path.stem.lower() in seen:
            wrong = f"the same ID as {seen[path.stem.lower()]}" + (f"; {wrong}" if wrong else "")
        seen[path.stem.lower()] = path.name
        if wrong:
            problems.append(f"{where}: {wrong}")
        else:
            entries.append(entry)
    return entries, problems


def read(root: Path, folder: str) -> List[dict]:
    """Every entry in ID order. Raises ValueError when one is damaged: a lost entry is lost coverage."""
    entries, problems = scan(root, folder)
    if problems:
        raise ValueError("; ".join(problems))
    return entries


def problems(root: Path) -> List[str]:
    """What `make check` and the gate refuse: a damaged or misnamed file, an ID used twice."""
    found = []
    if (root / OLD_LEDGER).exists():
        found.append(f"{OLD_LEDGER}: the ledger is one file per entry now; move this branch's entries into {LEDGER}/")
    try:
        parse((root / LEDGER / "about.json").read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        found.append(f"{LEDGER}/about.json: damaged: {error}")
    where: Dict[str, str] = {}
    for folder in FOLDERS:
        entries, wrong = scan(root, folder)
        found += wrong
        for entry in entries if folder in RUNS else []:
            if entry["id"] in where:
                found.append(f"{folder}/{entry['id']}.json: {where[entry['id']]} has an obligation with this ID too")
            where[entry["id"]] = folder
    return found


def render(entry: dict) -> str:
    return json.dumps(entry, indent=1, ensure_ascii=False) + "\n"
