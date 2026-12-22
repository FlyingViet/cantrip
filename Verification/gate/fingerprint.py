"""SHA-256 fingerprint of the sources a stamp vouches for.

Covers every file git tracks or would track (so uncommitted and new files count), read from
the working tree. Documentation, generated charts and the Windows clients are left out: they
are not built into the macOS app; the few files of them an obligation reads are covered.
"""

from __future__ import annotations

import hashlib
import os
import subprocess
from pathlib import Path
from typing import Dict, Iterable, Optional

EXCLUDED_PREFIXES = (
    "Specs/tla/charts/", ".github/", "Casks/", "windows/", "Clients/CantripGatewayMac/windows/",
)
EXCLUDED_SUFFIXES = (".md",)
# Read by an obligation, so a stamp vouches for them although their folder is left out.
READ_BY_OBLIGATIONS = ("Clients/CantripGatewayMac/windows/tests/host-policy-hooks.test.ts",
                       "Clients/CantripGatewayMac/windows/tests/checkpoint-host.test.ts")


def included(path: str) -> bool:
    if path in READ_BY_OBLIGATIONS:
        return True
    return not path.startswith(EXCLUDED_PREFIXES) and not path.endswith(EXCLUDED_SUFFIXES)


def list_files(root: Path) -> list:
    out = subprocess.run(
        ["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard"],
        cwd=str(root), capture_output=True, check=True,
    ).stdout.decode("utf-8", "surrogateescape")
    return sorted({p for p in out.split("\0") if p and included(p)})


def file_digest(path: Path) -> Optional[str]:
    try:
        if path.is_symlink():
            return hashlib.sha256(b"link:" + os.readlink(path).encode()).hexdigest()
        if not path.is_file():
            return None  # deleted in the working tree, or a submodule directory
        digest = hashlib.sha256()
        with open(path, "rb") as handle:
            for block in iter(lambda: handle.read(1 << 20), b""):
                digest.update(block)
        return digest.hexdigest()
    except OSError:
        return None


def manifest(root: Path) -> Dict[str, str]:
    out = {}
    for rel in list_files(root):
        digest = file_digest(root / rel)
        if digest is not None:
            out[rel] = digest
    return out


def digest_of(entries: Dict[str, str], prefixes: Optional[Iterable[str]] = None) -> str:
    """One hash over (path, content hash) pairs; `prefixes` narrows it to a suite's inputs."""
    wanted = tuple(prefixes) if prefixes else None
    digest = hashlib.sha256()
    for rel in sorted(entries):
        if wanted is None or rel.startswith(wanted) or rel in wanted:
            digest.update(rel.encode("utf-8", "surrogateescape") + b"\0" + entries[rel].encode() + b"\n")
    return digest.hexdigest()


def source_fingerprint(root: Path) -> dict:
    entries = manifest(root)
    return {"sha256": digest_of(entries), "files": len(entries), "manifest": entries}


def changes(old: Dict[str, str], new: Dict[str, str]) -> dict:
    return {
        "changed": sorted(p for p in new if p in old and old[p] != new[p]),
        "added": sorted(p for p in new if p not in old),
        "removed": sorted(p for p in old if p not in new),
    }


def binary_digest(path: Path) -> Optional[str]:
    return file_digest(path) if path.is_file() else None
