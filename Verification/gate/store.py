"""Where stamps, suite results, build records and the override log live.

Outside the repository (default ~/.cache/Cantrip/verify-gate, or $CANTRIP_VERIFY_CACHE), keyed
by content hashes, so checkouts with identical sources share a pass. This is a process gate
for people who want to follow it, not a security boundary: anyone who can write this folder
can forge a stamp.
"""

from __future__ import annotations

import hashlib
import json
import os
import time
from pathlib import Path
from typing import Optional

from . import SCHEMA

OVERRIDE_ENV = "CANTRIP_VERIFY_OVERRIDE"


def cache_root() -> Path:
    env = os.environ.get("CANTRIP_VERIFY_CACHE", "").strip()
    return Path(env) if env else Path.home() / ".cache" / "Cantrip" / "verify-gate"


def _write(path: Path, payload: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(path.suffix + f".tmp{os.getpid()}")
    tmp.write_text(json.dumps(payload, indent=1, sort_keys=True) + "\n")
    os.replace(tmp, path)


def _read(path: Path) -> Optional[dict]:
    try:
        data = json.loads(path.read_text())
        return data if isinstance(data, dict) else None
    except (OSError, ValueError):
        return None


def now_iso() -> str:
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())


# --- stamps -----------------------------------------------------------------------------------

def stamp_path(source_sha: str) -> Path:
    return cache_root() / "stamps" / f"{source_sha}.json"


def _checkout_key(root: Path) -> str:
    return hashlib.sha256(str(root.resolve()).encode()).hexdigest()[:24]


def write_stamp(root: Path, stamp: dict) -> Path:
    path = stamp_path(stamp["source"]["sha256"])
    _write(path, stamp)
    # The last pass in this checkout, kept so a stale stamp can say which files changed.
    _write(cache_root() / "latest" / f"{_checkout_key(root)}.json", stamp)
    return path


def read_stamp(source_sha: str) -> Optional[dict]:
    stamp = _read(stamp_path(source_sha))
    if not stamp or stamp.get("schema") != SCHEMA or not stamp.get("passed"):
        return None
    if stamp.get("source", {}).get("sha256") != source_sha:
        return None
    return stamp


def latest_stamp(root: Path) -> Optional[dict]:
    return _read(cache_root() / "latest" / f"{_checkout_key(root)}.json")


# --- suite results ----------------------------------------------------------------------------

def suite_path(name: str, inputs_sha: str) -> Path:
    return cache_root() / "suites" / f"{name}-{inputs_sha}.json"


def read_suite(name: str, inputs_sha: str) -> Optional[dict]:
    data = _read(suite_path(name, inputs_sha))
    return data if data and data.get("schema") == SCHEMA and data.get("inputs") == inputs_sha else None


def write_suite(name: str, inputs_sha: str, payload: dict) -> None:
    _write(suite_path(name, inputs_sha), dict(payload, schema=SCHEMA, inputs=inputs_sha, recorded_at=now_iso()))


# --- builds -----------------------------------------------------------------------------------

def build_path(binary_sha: str) -> Path:
    return cache_root() / "builds" / f"{binary_sha}.json"


def write_build(record: dict) -> Path:
    path = build_path(record["binary_sha256"])
    _write(path, record)
    return path


def read_build(binary_sha: str) -> Optional[dict]:
    return _read(build_path(binary_sha))


# --- overrides --------------------------------------------------------------------------------

def override_reason() -> Optional[str]:
    reason = os.environ.get(OVERRIDE_ENV, "").strip()
    return reason or None


def log_override(action: str, reason: str, root: Path, source_sha: str, why_blocked: str) -> dict:
    entry = {"at": now_iso(), "action": action, "reason": reason, "checkout": str(root),
             "source_sha256": source_sha, "blocked_because": why_blocked}
    path = cache_root() / "overrides.log"
    path.parent.mkdir(parents=True, exist_ok=True)
    with open(path, "a") as handle:
        handle.write(json.dumps(entry, sort_keys=True) + "\n")
    return entry


def override_log_path() -> Path:
    return cache_root() / "overrides.log"
