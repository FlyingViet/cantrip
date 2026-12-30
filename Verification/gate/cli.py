"""Scripts/verify-gate: run the gate, check the stamp, stamp a built app."""

from __future__ import annotations

import argparse
import json
import plistlib
import subprocess
import sys
import time
from pathlib import Path
from typing import Dict, List, Optional, Tuple

from . import SCHEMA, SUPPORT_TIERS, TIERS, checks, clients, contracts, fingerprint, ledger as ledger_module, lists, obligations, store, suites
from .model import Result

TAG = "[verify-gate]"
EMBEDDED = "Contents/Resources/verification-stamp.json"


def repo_root() -> Path:
    return Path(__file__).resolve().parents[2]


def short(sha: str) -> str:
    return (sha or "")[:12]


def say(text: str = "", err: bool = False) -> None:
    print(text, file=sys.stderr if err else sys.stdout, flush=True)


# --- evaluation -------------------------------------------------------------------------------

def evaluate(root: Path, payloads: Dict[str, dict], manifest: Optional[Dict[str, str]] = None) -> Tuple[List[Result], dict]:
    """Every obligation, from the suites' artifacts, the recorded client results, the fixtures and the live sources."""
    manifest = fingerprint.manifest(root) if manifest is None else manifest
    tlc, swift = payloads.get("tlc"), payloads.get("swift-host")
    ran = checks.Run(root, swift, payloads.get("make-check"), payloads.get("host-fast"), payloads.get("witness"),
                     payloads.get("mail-refresh"), payloads.get("no-cluster-build"))
    results: List[Result] = []
    results += obligations.model_checked(tlc)
    results += obligations.trace_conformance(swift)
    results += obligations.differential(swift)
    results += obligations.duo_sdk_build_settings(root)
    results.append(obligations.no_ui_smoothness_gate(root))
    results.append(obligations.ci_rerun_unassigned(root))
    results.append(obligations.release_build_vouched(root))
    results.append(obligations.cluster_commands_routed(root))
    results.append(obligations.witness_smoke_test(root))
    results += obligations.replay_fixtures(swift)
    damaged = lists.problems(root)
    for listed in (lambda: contracts.run_all(root), lambda: obligations.existing_suites(ran), lambda: clients.recorded_suites(root, manifest)):
        try:
            results += listed()
        except ValueError:
            pass  # a damaged file: said below
    results.append(clients.inputs_complete(root, manifest))
    results.append(obligations.fixtures_current())
    results.append(obligations.swift_inputs_complete())
    try:
        ledger = ledger_module.load(root)
    except (OSError, ValueError) as error:
        ledger = {"schema": None}
        results.append(Result("ledger-coverage", "GOVERNANCE", False, f"{lists.LEDGER} unreadable: {error}", extra={"problems": damaged}))
    else:
        by_id = {r.id: r for r in results}
        ids = [r.id for r in results]
        damaged += [f"{oid}: two obligations have this ID" for oid in sorted({i for i in ids if ids.count(i) > 1})]
        results.append(ledger_module.coverage_result(ledger, by_id, ledger_module.committed(root), damaged))
    return results, ledger


def counted(results: List[Result]) -> List[Result]:
    return [r for r in results if not r.probe]


def passing_stamp(root: Path, fp: dict) -> Optional[dict]:
    """The stamp for these sources, unless a client suite has failed on them since."""
    stamp = store.read_stamp(fp["sha256"])
    return None if stamp and clients.failing(root, fp["manifest"]) else stamp


def describe_stale(root: Path, fp: dict) -> List[str]:
    """Why there is no stamp for these sources, naming what changed since the last pass here."""
    lines = [f"No passing stamp for source fingerprint {short(fp['sha256'])} ({fp['files']} files)."]
    failed = clients.failing(root, fp["manifest"])
    if failed:
        lines.append(f"Client suites that failed on these sources: {', '.join(failed)}.")
    last = store.latest_stamp(root)
    if not last or not last.get("source", {}).get("manifest"):
        lines.append("The gate has not passed in this checkout yet.")
        return lines
    diff = fingerprint.changes(last["source"]["manifest"], fp["manifest"])
    total = sum(len(v) for v in diff.values())
    lines.append(f"{total} file{'s' if total != 1 else ''} changed since the last pass "
                 f"({short(last['source']['sha256'])}, {last.get('created_at', '?')}):")
    shown = [f"  M {p}" for p in diff["changed"]] + [f"  A {p}" for p in diff["added"]] + [f"  D {p}" for p in diff["removed"]]
    lines += shown[:15] + ([f"  ... and {len(shown) - 15} more"] if len(shown) > 15 else [])
    return lines


def referenced_states(manifest: Dict[str, str]) -> List[dict]:
    out = []
    for suite in suites.SUITES:
        if suite.referenced:
            last = suites.last_result(suite, manifest)
            when = f"({last.get('recorded_at', '?')}, {last.get('elapsed_s', '?')}s)" if last else ""
            state = ("not run for the current inputs" if not last
                     else f"passed for the current inputs {when}" if last.get("passed")
                     else f"FAILED for the current inputs {when}: {last.get('detail', '?')}")
            out.append({"name": suite.name, "title": suite.title, "state": state})
    return out


def pass_line(stamp: dict, cache_hit: str, elapsed: float) -> str:
    counts = stamp["obligations"]
    return (f"{TAG} PASS obligations={counts['passed']}/{counts['count']} cache_hit={cache_hit} "
            f"source={short(stamp['source']['sha256'])} unresolved={len(stamp.get('unresolved', []))} "
            f"time={elapsed:.1f}s")


def run(args) -> int:
    started = time.perf_counter()
    root = repo_root()
    fp = fingerprint.source_fingerprint(root)
    stamp = None if args.no_cache else passing_stamp(root, fp)
    full_failures: List[str] = []

    if stamp is None:
        payloads: Dict[str, dict] = {}
        for suite in suites.SUITES:
            if suite.referenced:
                continue
            payloads[suite.name] = suites.ensure(suite, root, fp["manifest"], not args.no_cache, say)
            state = "cached" if payloads[suite.name].get("cache_hit") else f"{payloads[suite.name].get('elapsed_s', 0)}s"
            say(f"{TAG} {suite.name}: {'ok' if payloads[suite.name]['passed'] else 'FAILED'} "
                f"({payloads[suite.name].get('detail', '')}; {state})")
        results, ledger = evaluate(root, payloads, fp["manifest"])
        after = fingerprint.source_fingerprint(root)
        failed = [r for r in counted(results) if not r.ok]
        suite_failed = [n for n, p in payloads.items() if not p["passed"]]
        moved = after["sha256"] != fp["sha256"]
        hits = sum(1 for p in payloads.values() if p.get("cache_hit"))
        cache_hit = "no" if hits == 0 else f"suites:{hits}/{len(payloads)}"
        record = {
            "schema": SCHEMA, "passed": not failed and not suite_failed and not moved,
            "created_at": store.now_iso(), "source": fp,
            "obligations": {"count": len(counted(results)), "passed": len([r for r in counted(results) if r.ok]),
                            "by_tier": _by_tier(results)},
            "results": [r.to_json() for r in results],
            "unresolved": [u.get("id") for u in ledger.get("unresolved_failures") or []],
            "suites": {n: {"inputs": p.get("inputs"), "elapsed_s": p.get("elapsed_s"), "cache_hit": bool(p.get("cache_hit"))}
                       for n, p in payloads.items()},
            "git": _git_state(root),
        }
        if not record["passed"]:
            _print_failure(record, results, payloads, suite_failed, moved, fp, after, time.perf_counter() - started, args)
            return 1
        store.write_stamp(root, record)
        stamp = record
    else:
        cache_hit = "yes"
        results = [Result.from_json(r) for r in stamp.get("results", [])]
        try:
            ledger = ledger_module.load(root)
        except (OSError, ValueError):
            ledger = {}

    if args.full or args.suite:
        for suite in suites.SUITES:
            if suite.referenced and (args.full or suite.name in args.suite):
                payload = suites.ensure(suite, root, fp["manifest"], not args.no_cache, say)
                say(f"{TAG} referenced {suite.name}: {'ok' if payload['passed'] else 'FAILED'} "
                    f"({'cached' if payload.get('cache_hit') else str(payload.get('elapsed_s', 0)) + 's'})")
                if not payload["passed"]:
                    full_failures.append(suite.name)
                    say(payload.get("log_tail", ""))
                    say(f"{TAG}   log: {payload.get('log')}")

    elapsed = time.perf_counter() - started
    if args.json:
        say(json.dumps({"passed": not full_failures, "cache_hit": cache_hit, "elapsed_s": round(elapsed, 2),
                        "source_sha256": fp["sha256"], "obligations": stamp["obligations"],
                        "unresolved": stamp.get("unresolved", []), "results": stamp.get("results", []),
                        "referenced_failed": full_failures}, indent=1))
        return 1 if full_failures else 0
    if args.ledger:
        say(ledger_module.render(ledger, {r.id: r for r in results}, referenced_states(fp["manifest"])))
        say()
    elif not args.quiet:
        tiers = stamp["obligations"].get("by_tier", {})
        say(f"{TAG} " + ", ".join(f"{tier} {tiers[tier]['passed']}/{tiers[tier]['count']}"
                                  for tier in TIERS + SUPPORT_TIERS if tier in tiers))
        for uid in stamp.get("unresolved", []):
            say(f"{TAG} unresolved: {uid}")
    if full_failures:
        say(f"{TAG} FAIL referenced suites failed: {', '.join(full_failures)} (the stamp for "
            f"{short(fp['sha256'])} stands; these are not part of it)")
        return 1
    say(pass_line(stamp, cache_hit, elapsed))
    return 0


def _by_tier(results: List[Result]) -> dict:
    out: Dict[str, dict] = {}
    for r in counted(results):
        tier = out.setdefault(r.tier, {"count": 0, "passed": 0})
        tier["count"] += 1
        tier["passed"] += 1 if r.ok else 0
    return out


def _git_state(root: Path) -> dict:
    def git(*argv):
        try:
            return subprocess.run(["git", *argv], cwd=str(root), capture_output=True, text=True, timeout=20).stdout.strip()
        except (OSError, subprocess.TimeoutExpired):
            return ""
    return {"head": git("rev-parse", "HEAD"), "uncommitted_files": len([l for l in git("status", "--porcelain").splitlines() if l])}


def _print_failure(record, results, payloads, suite_failed, moved, fp, after, elapsed, args) -> None:
    if args.json:
        say(json.dumps({"passed": False, "source_sha256": fp["sha256"], "obligations": record["obligations"],
                        "results": record["results"], "suites_failed": suite_failed}, indent=1))
        return
    for name in suite_failed:
        payload = payloads[name]
        say(f"{TAG} suite {name} failed ({payload.get('detail', '')}); log folder: {payload.get('log')}")
        if payload.get("log_tail"):
            say("    " + payload["log_tail"].replace("\n", "\n    "))
    for r in counted(results):
        if r.ok:
            continue
        say(f"{TAG} FAILED {r.id} [{r.tier}]: {r.detail}")
        if r.control is not None and not r.control.caught:
            say(f"    negative control not caught ({r.control.description}): {r.control.detail}")
        if r.counterexample:
            say(f"    counterexample: {r.counterexample}")
        for problem in r.extra.get("problems", []):
            say(f"    - {problem}")
    if moved:
        diff = fingerprint.changes(fp["manifest"], after["manifest"])
        names = diff["changed"] + diff["added"] + diff["removed"]
        say(f"{TAG} sources changed while the gate ran ({', '.join(names[:8])}); run it again")
    behind = clients.not_passing(repo_root(), fp["manifest"])
    if behind:
        say(f"{TAG} client suites without a pass for these sources: {', '.join(behind)}. "
            "Run: Scripts/verify-gate --record-client missing")
    counts = record["obligations"]
    say(f"{TAG} FAIL obligations={counts['passed']}/{counts['count']} source={short(fp['sha256'])} "
        f"time={elapsed:.1f}s (no stamp written)")


# --- stamp checks for the install paths -------------------------------------------------------

def blocked(action: str, why: List[str], root: Path, sha: str) -> int:
    """Fails closed, unless CANTRIP_VERIFY_OVERRIDE gives a reason: then it is logged and allowed."""
    reason = store.override_reason()
    if reason:
        store.log_override(action, reason, root, sha, why[0])
        say(f"{TAG} OVERRIDE: {action} continues without a passing stamp. Reason given: {reason}")
        say(f"{TAG} logged to {store.override_log_path()}")
        return 0
    say(f"{TAG} BLOCKED: {action} needs a passing verification stamp for these sources.", err=True)
    for line in why:
        say(f"  {line}", err=True)
    say("  Run: Scripts/verify-gate", err=True)
    say(f"  Emergency only: {store.OVERRIDE_ENV}=\"why\" {action}   (the reason is logged to "
        f"{store.override_log_path()})", err=True)
    return 1


def check_stamp(args) -> int:
    root = repo_root()
    fp = fingerprint.source_fingerprint(root)
    stamp = passing_stamp(root, fp)
    if stamp:
        counts = stamp["obligations"]
        say(f"{TAG} stamp ok: source={short(fp['sha256'])} obligations={counts['passed']}/{counts['count']} "
            f"passed {stamp.get('created_at', '?')}")
        return 0
    return blocked(args.action, describe_stale(root, fp), root, fp["sha256"])


def executable_of(app: Path) -> Path:
    name = "Cantrip"
    try:
        with open(app / "Contents" / "Info.plist", "rb") as handle:
            name = plistlib.load(handle).get("CFBundleExecutable") or name
    except (OSError, plistlib.InvalidFileException, ValueError):
        pass
    return app / "Contents" / "MacOS" / name


def embed_stamp(args) -> int:
    """Writes the stamp into a freshly assembled app, before it is signed."""
    root, app = repo_root(), Path(args.embed_stamp)
    fp = fingerprint.source_fingerprint(root)
    stamp = passing_stamp(root, fp)
    slim = {"schema": SCHEMA, "source": {"sha256": fp["sha256"], "files": fp["files"]}, "embedded_at": store.now_iso()}
    if stamp:
        slim.update(passed=True, obligations={k: stamp["obligations"][k] for k in ("count", "passed")},
                    gate_passed_at=stamp.get("created_at"), unresolved=stamp.get("unresolved", []))
    else:
        code = blocked(args.action, describe_stale(root, fp), root, fp["sha256"])
        if code != 0:
            return code
        slim.update(passed=False, override={"reason": store.override_reason(), "at": store.now_iso()})
    target = app / EMBEDDED
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text(json.dumps(slim, indent=1, sort_keys=True) + "\n")
    say(f"{TAG} stamped {app.name}: source={short(fp['sha256'])} "
        + ("gate passed" if stamp else "OVERRIDE (gate not passed)"))
    return 0


def record_build(args) -> int:
    """Ties the signed binary to the stamp inside its bundle."""
    app = Path(args.record_build)
    try:
        slim = json.loads((app / EMBEDDED).read_text())
    except (OSError, ValueError):
        say(f"{TAG} BLOCKED: {app} holds no verification stamp to record", err=True)
        return 1
    digest = fingerprint.binary_digest(executable_of(app))
    if not digest:
        say(f"{TAG} BLOCKED: {executable_of(app)} is not readable", err=True)
        return 1
    record = {"schema": SCHEMA, "binary_sha256": digest, "source_sha256": slim["source"]["sha256"],
              "passed": bool(slim.get("passed")), "recorded_at": store.now_iso()}
    if slim.get("override"):
        record["override"] = slim["override"]
    store.write_build(record)
    say(f"{TAG} build recorded: binary={short(digest)} source={short(record['source_sha256'])}")
    return 0


def app_problem(app: Path) -> Tuple[Optional[str], dict]:
    """The same checks as VerificationStamp.problem in Sources/Cantrip/VerificationStamp.swift."""
    info: dict = {}
    try:
        slim = json.loads((app / EMBEDDED).read_text())
    except (OSError, ValueError):
        return "it has no verification stamp (it was built without the verification gate)", info
    info["stamp"] = slim
    if slim.get("schema") != SCHEMA:
        return "its verification stamp has an unknown format", info
    source = (slim.get("source") or {}).get("sha256")
    if not source:
        return "its verification stamp names no source fingerprint", info
    overridden = bool((slim.get("override") or {}).get("reason"))
    if not slim.get("passed") and not overridden:
        return "its verification stamp records a gate that did not pass", info
    digest = fingerprint.binary_digest(executable_of(app))
    info["binary_sha256"] = digest
    if not digest:
        return "its executable can't be read", info
    record = store.read_build(digest)
    if not record:
        return f"its executable (sha256 {short(digest)}) has no build record, so the stamp was not made for it", info
    if record.get("source_sha256") != source:
        return "its executable was built from different sources than its stamp vouches for", info
    return None, info


def check_app(args) -> int:
    root, app = repo_root(), Path(args.check_app)
    if not app.is_dir():
        say(f"{TAG} {app}: no such app", err=True)
        return 1
    problem, info = app_problem(app)
    digest = info.get("binary_sha256") or fingerprint.binary_digest(executable_of(app))
    if problem:
        say(f"{TAG} NOT VERIFIED: {app} (binary {short(digest or '') or 'unreadable'}): {problem}")
        return 1
    slim = info["stamp"]
    how = (f"gate passed {slim.get('gate_passed_at', '?')}, {slim.get('obligations', {}).get('passed', '?')} obligations"
           if slim.get("passed") else f"built under a logged override: {slim['override']['reason']}")
    say(f"{TAG} VERIFIED: {app} binary={short(digest)} built from source={short(slim['source']['sha256'])} ({how})")
    fp = fingerprint.source_fingerprint(root)
    if fp["sha256"] == slim["source"]["sha256"]:
        say(f"{TAG} this checkout is at the same source fingerprint")
    else:
        say(f"{TAG} this checkout has moved on to source={short(fp['sha256'])}: the app does not contain its changes")
    return 0 if slim.get("passed") else 1


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(
        prog="verify-gate",
        description="Cantrip's cumulative verification gate. With no option: run every obligation "
                    "(or reuse the stamp for unchanged sources) and print PASS or FAIL.")
    parser.add_argument("--no-cache", action="store_true", help="cold run: ignore the stamp and every cached suite result")
    parser.add_argument("--full", action="store_true", help="also run the referenced suites (simulators, make test)")
    parser.add_argument("--suite", action="append", default=[], metavar="NAME",
                        choices=[s.name for s in suites.SUITES if s.referenced],
                        help="also run one referenced suite (repeatable): " + ", ".join(
                            s.name for s in suites.SUITES if s.referenced))
    parser.add_argument("--record-client", action="append", default=[], metavar="NAME",
                        choices=["missing"] + list(clients.BY_NAME),
                        help="run a client suite and record its result for these sources (repeatable): missing, "
                             + ", ".join(clients.BY_NAME))
    parser.add_argument("--record-ci", action="append", default=[], metavar="NAME=RUN",
                        help="record a finished GitHub Actions run of a client suite instead")
    parser.add_argument("--ledger", action="store_true", help="print the ledger with every obligation's result")
    parser.add_argument("--json", action="store_true", help="machine-readable result")
    parser.add_argument("--quiet", action="store_true", help="print only the PASS or FAIL line")
    parser.add_argument("--check-stamp", action="store_true",
                        help="only check that these sources have a passing stamp; runs nothing")
    parser.add_argument("--action", default="this step", help="what is being gated, for messages and the override log")
    parser.add_argument("--embed-stamp", metavar="APP", help="write the stamp into an assembled app before signing")
    parser.add_argument("--record-build", metavar="APP", help="record a signed app's binary against its stamp")
    parser.add_argument("--check-app", metavar="APP", help="is this app's binary one the gate vouched for?")
    args = parser.parse_args(argv)
    if args.record_client or args.record_ci:
        return clients.record(repo_root(), args.record_client, args.record_ci, say)
    if args.check_stamp:
        return check_stamp(args)
    if args.embed_stamp:
        return embed_stamp(args)
    if args.record_build:
        return record_build(args)
    if args.check_app:
        return check_app(args)
    return run(args)
