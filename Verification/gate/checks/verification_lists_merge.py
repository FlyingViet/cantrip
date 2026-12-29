"""Two branches that each add an entry to every verification list merge by themselves, in either order.

Real git, this repository's own .gitattributes and lists, in a throwaway repository.
"""

from __future__ import annotations

import os
import shutil
import subprocess
import tempfile
from pathlib import Path
from typing import Dict

from .. import lists
from ..model import Control, Result
from . import Run

WAYS = ("merge", "rebase", "cherry-pick")
SHARED = f"{lists.LEDGER}/entries/prompt-hidden-until-reopen.json"


def additions(name: str) -> Dict[str, str]:
    """What a child tab with one bug fix adds: a file in each list."""
    suite, contract, client = f"suite-{name}", f"contract-{name}", f"recorded-{name}"
    entries = [(f"{lists.LEDGER}/obligations", dict(id=oid, tier=tier, exercises=exercises, summary=f"{name} works"))
               for oid, tier, exercises in ((suite, "EXISTING SUITE", "real-code"), (contract, "SOURCE CONTRACT", "source-text"),
                                            (client, "RECORDED SUITE", "real-code"))]
    entries += [
        (f"{lists.LEDGER}/entries", dict(
            id=f"{name}-broke", title=f"{name} broke", refs={"handoffs": [], "commits": []}, status="fixed",
            install={"host": "pending install", "clients": "n/a", "evidence": "seen"}, obligations=[suite, contract, client])),
        (f"{lists.LEDGER}/unresolved", dict(id=f"{name}-open", kind="open gap", summary="s", evidence="e", closes_when="c")),
        (f"{lists.CHECKS}/suites", dict(id=suite, classes=[f"{name.title()}XCTests"], what=f"{name} works")),
        (f"{lists.CHECKS}/contracts", dict(id=contract, summary="s", clauses=[{"file": "a.swift", "snippets": [name]}],
                                           mutation={"file": "a.swift", "old": name, "new": ""})),
        (f"{lists.CHECKS}/client-suites", dict(id=client, what=f"{name} works", needs={"ios-tests": [f"{name.title()}Tests"]})),
    ]
    out = {f"{folder}/{entry['id']}.json": lists.render(entry) for folder, entry in entries}
    out[f"{lists.MODULES}/{name}_code.py"] = f'def check(run):\n    return run.suite("suite-{name}-code", ["X"], "x")\n'
    return out


class Repository:
    """A repository with this one's lists on `main`."""

    def __init__(self, source: Path, folder: Path):
        self.root = folder
        folder.mkdir()
        shutil.copy(source / ".gitattributes", folder)
        for part in (lists.LEDGER, lists.CHECKS, lists.MODULES):
            shutil.copytree(source / part, folder / part, ignore=shutil.ignore_patterns("__pycache__"))
        self.git("init", "-q", "-b", "main")
        self.commit("Start")

    def git(self, *argv: str) -> str:
        env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
        env.update(GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_SYSTEM=os.devnull, GIT_EDITOR="true", GIT_AUTHOR_NAME="t",
                   GIT_AUTHOR_EMAIL="t@invalid", GIT_COMMITTER_NAME="t", GIT_COMMITTER_EMAIL="t@invalid")
        return subprocess.run(["git", *argv], cwd=self.root, check=True, capture_output=True, text=True, env=env, timeout=60).stdout.strip()

    def commit(self, message: str) -> None:
        self.git("add", "-A")
        self.git("commit", "-q", "-m", message)

    def branch(self, name: str, files: Dict[str, str]) -> None:
        self.git("checkout", "-q", "-b", name, "main")
        for path, text in files.items():
            (self.root / path).write_text(text, encoding="utf-8")
        self.commit(name)

    def land(self, way: str, *order: str) -> str:
        """The tree once `order` landed one by one, or "conflict: <files>"."""
        self.git("checkout", "-q", "-B", "landing", "main")
        for name in order:
            try:
                if way == "merge":
                    self.git("merge", "-q", "--no-edit", name)
                elif way == "rebase":
                    self.git("checkout", "-q", "-B", "work", name)
                    self.git("rebase", "-q", "landing")
                    self.git("checkout", "-q", "-B", "landing", "work")
                else:
                    self.git("cherry-pick", name)
            except subprocess.CalledProcessError:
                files = self.git("diff", "--name-only", "--diff-filter=U")
                self.git(way, "--abort")
                return f"conflict: {files}"
        return self.git("rev-parse", "HEAD^{tree}")

    def land_both(self, one: str, two: str) -> Dict[tuple, str]:
        return {(way, order): self.land(way, *order) for way in WAYS for order in ((one, two), (two, one))}


def check(run: Run) -> Result:
    oid, tier = "suite-verification-lists-merge", "EXISTING SUITE"
    try:
        with tempfile.TemporaryDirectory() as folder:
            repo = Repository(run.root, Path(folder).resolve() / "repo")
            # "aa" and "ab" sort next to each other: in one file, they would be the same place.
            repo.branch("one", additions("aa"))
            repo.branch("two", additions("ab"))
            landed = repo.land_both("one", "two")
            merged = len(set(landed.values())) == 1 and not any(t.startswith("conflict") for t in landed.values())
            broken = lists.problems(repo.root)
            # One entry changed on both sides, in lines far apart.
            entry = lists.parse((run.root / SHARED).read_text(encoding="utf-8"))
            repo.branch("title", {SHARED: lists.render(dict(entry, title="Another title"))})
            repo.branch("obligations", {SHARED: lists.render(dict(entry, obligations=entry["obligations"] + ["suite-make-check"]))})
            stopped = set(repo.land_both("title", "obligations").values()) == {f"conflict: {SHARED}"}
            # Broken on purpose: the lists without their .gitattributes, and as one file.
            repo.git("checkout", "-q", "main")
            (repo.root / ".gitattributes").write_text("")
            ids = sorted(p.stem for p in (repo.root / lists.LEDGER / "entries").iterdir())
            (repo.root / "one-file").write_text("\n".join(ids))
            repo.commit("Broken")
            unseen = not repo.land("merge", "title", "obligations").startswith("conflict")
            for name in ("aa", "ab"):
                repo.branch(f"line-{name}", {"one-file": "\n".join(sorted(ids + [f"{name}-broke"]))})
            clash = repo.land("merge", "line-aa", "line-ab") == "conflict: one-file"
    except (OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
        return Result(oid, tier, False, f"couldn't run: {error}", Control("the lists as one file", False, "did not run"))
    passed = merged and not broken and stopped
    return Result(
        oid, tier, passed,
        "two branches that each add to every list land in either order by merge, rebase and cherry-pick with one result; "
        "an entry both changed stops as a conflict" if passed
        else f"additions: {landed}; problems: {broken[:3]}; a twice-changed entry stopped: {stopped}",
        Control("the same lists as one file, and without their .gitattributes", clash and unseen,
                "the additions conflict, and a twice-changed entry merges unseen" if clash and unseen
                else f"conflict in one file: {clash}, merged unseen: {unseen}"))
