"""The verification gate's own tests (`make test-verify-gate`): seconds, no Swift, no TLC.

They cover what must fail closed: a stale or missing stamp, an out-of-spec trace step, a ledger
that lost coverage, a stamp copied onto another binary, and that an override is logged.
"""

from __future__ import annotations

import contextlib
import copy
import io
import json
import os
import random
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "Verification"))

from gate import SCHEMA, checks, cli, clients, contracts, fingerprint, ledger, lists, obligations, store, suites  # noqa: E402
from gate.checks import verification_lists_merge as list_merge  # noqa: E402
from gate.model import Control, Result  # noqa: E402
from reference import duo_sdk_settings, engine_recovery, limit_phrases, replay_window  # noqa: E402
from specs import engine  # noqa: E402


def git(cwd: Path, *argv: str) -> None:
    subprocess.run(["git", *argv], cwd=str(cwd), check=True, capture_output=True,
                   env=dict(os.environ, GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_SYSTEM=os.devnull,
                            GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@invalid", GIT_COMMITTER_NAME="t",
                            GIT_COMMITTER_EMAIL="t@invalid"))


class Sandbox(unittest.TestCase):
    """A throwaway checkout and gate cache; nothing touches the real ones."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        base = Path(self.tmp.name).resolve()
        self.repo, self.cache = base / "repo", base / "cache"
        (self.repo / "Sources").mkdir(parents=True)
        (self.repo / "Sources" / "a.swift").write_text("let a = 1\n")
        (self.repo / "notes.md").write_text("docs\n")
        (self.repo / ".gitignore").write_text("*.app/\nbuild/\n")
        git(self.repo, "init", "-q")
        git(self.repo, "add", "-A")
        git(self.repo, "commit", "-q", "-m", "seed")
        patches = [mock.patch.dict(os.environ, {"CANTRIP_VERIFY_CACHE": str(self.cache)}),
                   mock.patch.object(cli, "repo_root", lambda: self.repo)]
        for patch in patches:
            patch.start()
            self.addCleanup(patch.stop)
        os.environ.pop(store.OVERRIDE_ENV, None)

    def stamp_current_sources(self) -> dict:
        fp = fingerprint.source_fingerprint(self.repo)
        stamp = {"schema": SCHEMA, "passed": True, "created_at": store.now_iso(), "source": fp,
                 "obligations": {"count": 3, "passed": 3, "by_tier": {}}, "results": [], "unresolved": []}
        store.write_stamp(self.repo, stamp)
        return stamp

    def call(self, *argv: str):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = cli.main(list(argv))
        return code, out.getvalue(), err.getvalue()

    def make_app(self, name: str = "Cantrip.app", binary: bytes = b"binary-one") -> Path:
        app = self.repo / name
        (app / "Contents" / "MacOS").mkdir(parents=True)
        (app / "Contents" / "MacOS" / "Cantrip").write_bytes(binary)
        return app


class FingerprintTests(Sandbox):
    def test_uncommitted_edits_and_new_files_change_the_fingerprint(self):
        first = fingerprint.source_fingerprint(self.repo)
        (self.repo / "Sources" / "a.swift").write_text("let a = 2\n")
        edited = fingerprint.source_fingerprint(self.repo)
        self.assertNotEqual(first["sha256"], edited["sha256"])
        (self.repo / "Sources" / "new.swift").write_text("let b = 1\n")
        added = fingerprint.source_fingerprint(self.repo)
        self.assertNotEqual(edited["sha256"], added["sha256"])
        diff = fingerprint.changes(first["manifest"], added["manifest"])
        self.assertEqual(diff, {"changed": ["Sources/a.swift"], "added": ["Sources/new.swift"], "removed": []})

    def test_docs_ignored_files_and_build_output_do_not(self):
        first = fingerprint.source_fingerprint(self.repo)
        (self.repo / "notes.md").write_text("other docs\n")
        (self.repo / "build").mkdir()
        (self.repo / "build" / "out.o").write_text("x")
        self.make_app()
        self.assertEqual(first["sha256"], fingerprint.source_fingerprint(self.repo)["sha256"])

    def test_deleting_a_file_changes_it(self):
        first = fingerprint.source_fingerprint(self.repo)
        (self.repo / "Sources" / "a.swift").unlink()
        self.assertNotEqual(first["sha256"], fingerprint.source_fingerprint(self.repo)["sha256"])


class StampGateTests(Sandbox):
    def test_no_stamp_blocks_with_a_clear_message(self):
        code, out, err = self.call("--check-stamp", "--action", "make app")
        self.assertEqual(code, 1)
        self.assertIn("BLOCKED: make app needs a passing verification stamp", err)
        self.assertIn("has not passed in this checkout yet", err)
        self.assertIn("Scripts/verify-gate", err)
        self.assertFalse(store.override_log_path().exists())

    def test_current_stamp_passes_and_an_edit_invalidates_it_naming_the_file(self):
        self.stamp_current_sources()
        code, out, _ = self.call("--check-stamp", "--action", "make app")
        self.assertEqual(code, 0, out)
        self.assertIn("stamp ok", out)
        (self.repo / "Sources" / "a.swift").write_text("let a = 3\n")
        code, _, err = self.call("--check-stamp", "--action", "make app")
        self.assertEqual(code, 1)
        self.assertIn("1 file changed since the last pass", err)
        self.assertIn("M Sources/a.swift", err)

    def test_a_failed_or_mislabelled_stamp_is_not_accepted(self):
        stamp = self.stamp_current_sources()
        sha = stamp["source"]["sha256"]
        path = store.stamp_path(sha)
        path.write_text(json.dumps(dict(stamp, passed=False)))
        self.assertIsNone(store.read_stamp(sha))
        path.write_text(json.dumps(dict(stamp, source=dict(stamp["source"], sha256="0" * 64))))
        self.assertIsNone(store.read_stamp(sha))
        path.write_text("{not json")
        self.assertIsNone(store.read_stamp(sha))
        self.assertEqual(self.call("--check-stamp")[0], 1)

    def test_override_is_allowed_only_with_a_reason_and_is_logged(self):
        with mock.patch.dict(os.environ, {store.OVERRIDE_ENV: "   "}):
            self.assertEqual(self.call("--check-stamp", "--action", "make app")[0], 1)
        self.assertFalse(store.override_log_path().exists())
        with mock.patch.dict(os.environ, {store.OVERRIDE_ENV: "gate host offline, shipping a hotfix"}):
            code, out, _ = self.call("--check-stamp", "--action", "make app")
        self.assertEqual(code, 0)
        self.assertIn("OVERRIDE", out)
        entries = [json.loads(line) for line in store.override_log_path().read_text().splitlines()]
        self.assertEqual(len(entries), 1)
        self.assertEqual(entries[0]["action"], "make app")
        self.assertEqual(entries[0]["reason"], "gate host offline, shipping a hotfix")
        self.assertEqual(entries[0]["source_sha256"], fingerprint.source_fingerprint(self.repo)["sha256"])
        self.assertIn("No passing stamp", entries[0]["blocked_because"])


class BuiltAppTests(Sandbox):
    def test_stamp_is_embedded_recorded_and_bound_to_the_binary(self):
        stamp = self.stamp_current_sources()
        app = self.make_app()
        self.assertEqual(self.call("--embed-stamp", str(app), "--action", "make app")[0], 0)
        embedded = json.loads((app / cli.EMBEDDED).read_text())
        self.assertTrue(embedded["passed"])
        self.assertEqual(embedded["source"]["sha256"], stamp["source"]["sha256"])
        self.assertNotIn("manifest", embedded["source"])
        self.assertIsNotNone(cli.app_problem(app)[0], "no build record yet")
        self.assertEqual(self.call("--record-build", str(app))[0], 0)
        self.assertIsNone(cli.app_problem(app)[0])
        code, out, _ = self.call("--check-app", str(app))
        self.assertEqual(code, 0, out)
        self.assertIn("VERIFIED", out)
        self.assertIn("same source fingerprint", out)

        # The same stamp on a different binary is not a verified build.
        (app / "Contents" / "MacOS" / "Cantrip").write_bytes(b"binary-two")
        code, out, _ = self.call("--check-app", str(app))
        self.assertEqual(code, 1)
        self.assertIn("NOT VERIFIED", out)
        self.assertIn("no build record", out)

    def test_app_without_a_stamp_is_not_verified(self):
        code, out, _ = self.call("--check-app", str(self.make_app()))
        self.assertEqual(code, 1)
        self.assertIn("no verification stamp", out)

    def test_embedding_fails_closed_without_a_stamp(self):
        app = self.make_app()
        code, _, err = self.call("--embed-stamp", str(app), "--action", "make app")
        self.assertEqual(code, 1)
        self.assertIn("BLOCKED", err)
        self.assertFalse((app / cli.EMBEDDED).exists())

    def test_override_build_is_marked_as_one(self):
        app = self.make_app()
        with mock.patch.dict(os.environ, {store.OVERRIDE_ENV: "simulator pool down"}):
            self.assertEqual(self.call("--embed-stamp", str(app), "--action", "make app")[0], 0)
        embedded = json.loads((app / cli.EMBEDDED).read_text())
        self.assertFalse(embedded["passed"])
        self.assertEqual(embedded["override"]["reason"], "simulator pool down")
        self.assertEqual(self.call("--record-build", str(app))[0], 0)
        code, out, _ = self.call("--check-app", str(app))
        self.assertEqual(code, 1, "an override build is installable, but never reported as gate-verified")
        self.assertIn("logged override", out)

    def test_checkout_that_moved_on_is_reported(self):
        self.stamp_current_sources()
        app = self.make_app()
        self.call("--embed-stamp", str(app))
        self.call("--record-build", str(app))
        (self.repo / "Sources" / "a.swift").write_text("let a = 9\n")
        code, out, _ = self.call("--check-app", str(app))
        self.assertEqual(code, 0)
        self.assertIn("moved on", out)


def random_walk(spec, steps: int, seed: int) -> dict:
    rng = random.Random(seed)
    state = spec.init()
    trace = {"spec": spec.name, "constants": {}, "seed": seed, "init": engine.state_to_json(state), "steps": []}
    for _ in range(steps):
        label, state = rng.choice(list(spec.next(state)))
        trace["steps"].append({"action": label, "state": engine.state_to_json(state)})
    return trace


class TraceConformanceTests(unittest.TestCase):
    def test_spec_walks_conform_and_an_injected_out_of_spec_step_is_rejected(self):
        for name in ("BackendFailoverLifecycle", "SSEResyncReplay", "InputPromptDelivery"):
            injected = 0
            for seed in range(24):
                spec = obligations.SPECS[name]({})
                trace = random_walk(spec, 40, seed)
                self.assertIsNone(engine.check_trace(spec, trace), f"{name} seed {seed}")
                mutated = obligations.inject_forbidden_step(trace)
                if mutated is None:
                    continue  # this walk never reached a state where the broken variant differs
                injected += 1
                verdict = engine.check_trace(spec, mutated)
                self.assertIsNotNone(verdict, f"{name} seed {seed}: the injected step was accepted")
                self.assertEqual(verdict["step"], len(mutated["steps"]))
                self.assertTrue(mutated["steps"][-1]["injected"])
            self.assertGreaterEqual(injected, 1, f"{name}: no walk offered a forbidden step")

    def test_gapped_replay_injected_into_a_stale_tab_trace_is_rejected_at_that_step(self):
        fixture = json.loads((ROOT / "Verification/fixtures/traces/stale_tab_catchup.json").read_text())
        spec = obligations.SPECS["SSEResyncReplay"](fixture["constants"])
        conforming = dict(fixture, steps=fixture["corrected"]["steps"][:5])
        self.assertIsNone(engine.check_trace(spec, conforming))
        mutated = obligations.inject_forbidden_step(conforming)
        self.assertEqual(mutated["steps"][-1]["action"], "ClientReconnect")
        self.assertEqual(mutated["steps"][-1]["state"]["clientDelivered"], [1, 3, 4], "frame 2 is lost")
        verdict = engine.check_trace(spec, mutated)
        self.assertEqual((verdict["step"], verdict["action"]), (6, "ClientReconnect"))

    def test_a_step_under_the_wrong_action_name_is_rejected(self):
        spec = obligations.SPECS["SSEResyncReplay"]({})
        trace = random_walk(spec, 6, 3)
        trace["steps"][0]["action"] = "CompleteResyncSnapshot"
        self.assertIn("allowed only as", engine.check_trace(spec, trace)["reason"])

    def test_wrong_initial_state_is_rejected(self):
        spec = obligations.SPECS["InputPromptDelivery"]({})
        trace = random_walk(spec, 3, 1)
        trace["init"]["hostPendingCount"] = 1
        self.assertEqual(engine.check_trace(spec, trace)["step"], 0)

    def test_committed_fixtures_replay_as_recorded(self):
        for result in obligations.replay_fixtures(None):
            if result.id in ("fixture-individual-quota-phrase", "fixture-log-write-enospc",
                             "fixture-engine-stale-launch-constraint", "fixture-backend-contract"):
                continue  # needs the Swift recording
            self.assertTrue(result.ok, f"{result.id}: {result.detail} / {result.control.detail}")

    def test_log_write_fixture_accepts_a_host_that_survives_and_rejects_the_abort(self):
        fixture = json.loads((ROOT / "Verification/fixtures/traces/log_write_enospc.json").read_text())
        survived = dict(fixture["corrected"], note_written=True, closed_descriptor_threw=True)
        self.assertIsNone(obligations.log_write_problem(fixture, survived))
        self.assertIn("aborted after write 2", obligations.log_write_problem(fixture, fixture["recorded_bug"]))
        # A report per dropped line, a silent drop and a raising descriptor are each rejected.
        self.assertIn("failure reports", obligations.log_write_problem(fixture, dict(survived, failure_reports=3)))
        self.assertIn("failure reports", obligations.log_write_problem(fixture, dict(survived, failure_reports=0)))
        self.assertIn("how many lines", obligations.log_write_problem(fixture, dict(survived, note_written=False)))
        self.assertIn("closed descriptor", obligations.log_write_problem(fixture, dict(survived, closed_descriptor_threw=False)))
        by_id = {r.id: r for r in obligations.replay_fixtures({"artifacts": {"log_write_failures.json": survived}})}
        self.assertTrue(by_id["fixture-log-write-enospc"].ok)
        self.assertFalse({r.id: r for r in obligations.replay_fixtures(None)}["fixture-log-write-enospc"].passed)

    def test_backend_contract_judge_accepts_the_contract_and_rejects_every_old_defect(self):
        specs = ROOT / "Specs/turn-events"
        contract = json.loads((specs / "backend-contract.v1.json").read_text())
        table = json.loads((specs / "capabilities.v1.json").read_text())["backendContract"]

        def outcome(case, declared):
            """An outcome that keeps the contract, written from the contract itself."""
            want = case["expect"] if declared[case["item"]] is True else case["whenUnsupported"]
            tool, steered = want.get("tool"), want.get("steered")
            kind = want.get("terminal", "failure")
            reason = want.get("reason", "finished" if kind == "done" else "unknown")
            return {
                "text": want.get("text", ""), "thinking": want.get("thinking", ""), "endsLast": True,
                "ends": [{"kind": kind, "message": want.get("failureContains", "It stopped.")}],
                "reasons": [{"reason": reason if isinstance(reason, str) else reason[0], "code": None, "beforeEnd": True,
                             "message": want.get("reasonText", "It stopped.")}],
                "tools": [{"id": "1", "state": state, "command": tool.get("command"), "output": tool["outputContains"]}
                          for state in ("running", tool["state"])] if tool else [],
                "usage": [dict(want["usage"], complete=True)] if "usage" in want else [],
                "limits": [{"code": "limit", "lifts": True, "beforeEnd": True}] if want.get("usageLimit") else [],
                "steer": None if steered is None else "accepted" if steered else "notSent",
                "image": declared["imageDelivery"] if want.get("imageReadable") else None,
            }

        outcomes = {name: {case["id"]: outcome(case, declared) for case in contract["cases"]}
                    for name, declared in table["backends"].items()}

        def run(rows):
            swift = {"artifacts": {"backend_contract.json": {"outcomes": rows}}}
            return {r.id: r for r in obligations.replay_fixtures(swift)}["fixture-backend-contract"]

        self.assertTrue(run(outcomes).ok, run(outcomes).detail + run(outcomes).control.detail)
        self.assertIn("all 16 rejected", run(outcomes).control.detail)
        # A missing backend, a missing case and a declared gap that works after all each fail.
        self.assertIn("Codex text.streamed: no recorded outcome", run({k: v for k, v in outcomes.items() if k != "Codex"}).detail)
        lost = dict(outcomes, Copilot={k: v for k, v in outcomes["Copilot"].items() if k != "usage.turn"})
        self.assertIn("Copilot usage.turn: no recorded outcome", run(lost).detail)
        works = dict(outcomes, Antigravity=dict(outcomes["Antigravity"], **{"steering.midTurn": outcomes["Codex"]["steering.midTurn"]}))
        self.assertIn("declared unsupported, but it works", run(works).detail)
        self.assertFalse({r.id: r for r in obligations.replay_fixtures(None)}["fixture-backend-contract"].passed)
        # Every bug the ledger calls fixed through this fixture has its old outcome in it.
        defects = json.loads((ROOT / "Verification/fixtures/traces/backend_contract_defects.json").read_text())["defects"]
        named = {e["id"] for e in ledger.load(ROOT)["entries"]
                 if "fixture-backend-contract" in e["obligations"]}
        self.assertEqual({d["ledger_entry"] for d in defects} | {"backends-drifted-unnoticed"}, named)

    def test_engine_recovery_reference_recovers_from_the_incident_and_the_old_rule_does_not(self):
        fixture = json.loads((ROOT / "Verification/fixtures/traces/engine_stale_launch_constraint.json").read_text())
        repairs, horizon = ["reregister", "launchDirectly"], fixture["observed_for_s"]
        fixed = engine_recovery.simulate(engine_recovery.next_action, fixture["scenario"], repairs, horizon)
        self.assertEqual(fixed, {"running_after_s": 31, "repairs": ["reregister"]})
        self.assertIsNone(obligations.engine_replay_problem(fixture, fixed))
        before = engine_recovery.simulate(engine_recovery.next_action_before_fix, fixture["scenario"], repairs, horizon)
        self.assertEqual(before, fixture["recorded_bug"])
        self.assertIn("no engine is running again", obligations.engine_replay_problem(fixture, before))
        # Too late, too eager and the wrong repair are each rejected.
        self.assertIn("only after", obligations.engine_replay_problem(fixture, {"running_after_s": 51, "repairs": ["reregister"]}))
        self.assertIn("before the supervisor", obligations.engine_replay_problem(fixture, {"running_after_s": 5, "repairs": ["reregister"]}))
        self.assertIn("instead of", obligations.engine_replay_problem(fixture, {"running_after_s": 40, "repairs": ["launchDirectly"]}))
        # A launchd that can respawn is left alone.
        healthy = dict(fixture["scenario"], spawn_fails_until_registered_again=False)
        self.assertEqual(engine_recovery.simulate(engine_recovery.next_action, healthy, repairs, horizon),
                         {"running_after_s": 10, "repairs": []})
        # A registration that does not help is followed by a direct start, then by giving up.
        self.assertEqual([engine_recovery.next_action(False, e, n, s, repairs) for e, n, s in
                          ((29, 0, 29), (30, 0, 30), (49, 1, 19), (50, 1, 20), (69, 2, 19), (70, 2, 20))],
                         ["wait", "reregister", "wait", "launchDirectly", "wait", "giveUp"])
        row = {"hostRunning": False, "elapsed": 30, "repairsTried": 0, "sinceLastRepair": 30, "repairs": repairs,
               "action": "reregister"}
        self.assertEqual(obligations.engine_decision_mismatches([row]), [])
        self.assertEqual(len(obligations.engine_decision_mismatches([dict(row, action="wait")])), 1)
        recording = {"policy": fixture["policy"], "replay": fixed, "decisions": [row]}
        by_id = {r.id: r for r in obligations.replay_fixtures({"artifacts": {"engine_recovery.json": recording}})}
        self.assertTrue(by_id["fixture-engine-stale-launch-constraint"].ok, by_id["fixture-engine-stale-launch-constraint"].detail)
        other = dict(recording, policy={"confirm_within": 300, "repair_settles": 20})
        by_id = {r.id: r for r in obligations.replay_fixtures({"artifacts": {"engine_recovery.json": other}})}
        self.assertFalse(by_id["fixture-engine-stale-launch-constraint"].passed)

    def test_fixtures_are_what_the_generators_write(self):
        result = obligations.fixtures_current()
        self.assertTrue(result.ok, result.detail)


class ExecutableSpecTests(unittest.TestCase):
    def test_specs_hold_and_broken_variants_violate_the_named_invariant(self):
        for name, make in obligations.SPECS.items():
            self.assertIsNone(engine.explore(make({}))["violation"], name)
            broken = engine.explore(make({}, broken=True))
            self.assertEqual(broken["violation"], obligations.BROKEN_INVARIANT[name], name)
            self.assertGreater(len(broken["trace"]), 1)


class ReferenceTests(unittest.TestCase):
    PHRASE = "Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 4h44m53s."

    def test_quota_phrase_is_a_usage_limit_only_with_the_quota_rule(self):
        self.assertEqual(limit_phrases.classify(self.PHRASE), "usageLimit")
        self.assertEqual(limit_phrases.expected_row(self.PHRASE)["resetSeconds"], 17093)
        self.assertEqual(limit_phrases.classify(self.PHRASE, limit_phrases.is_limit_error_before_quota_fix), "failover")
        self.assertEqual(limit_phrases.classify("Disk quota reached"), "failover")

    def test_replay_window_never_skips_a_frame(self):
        for published in range(0, 7):
            for ring in range(1, 5):
                for gap in range(1, 6):
                    for cursor in range(0, published + 2):
                        got = replay_window.select(published, ring, gap, cursor)
                        if got["kind"] == "replay" and got["frames"]:
                            self.assertEqual(got["frames"], list(range(cursor + 1, published + 1)))
        lossy = replay_window.select_ring_tail_bug(4, 2, 3, 1)
        self.assertEqual(lossy["frames"], [3, 4], "the broken reference drops frame 2")
        self.assertEqual(replay_window.select(4, 2, 3, 1)["kind"], "resync")


class ReferencedSuiteTests(Sandbox):
    def test_a_failed_referenced_suite_is_shown_as_failed_and_run_again(self):
        runs, outcome = [], {"passed": False}

        def run(root, work):
            runs.append(1)
            return {"passed": outcome["passed"], "exit": 0 if outcome["passed"] else 1,
                    "detail": "passed" if outcome["passed"] else "exit 1", "artifacts": {}, "log_tail": ""}

        suite = suites.Suite("demo", "demo suite", None, run, referenced=True)
        manifest = fingerprint.source_fingerprint(self.repo)["manifest"]
        with mock.patch.object(suites, "SUITES", [suite]):
            self.assertIn("not run", cli.referenced_states(manifest)[0]["state"])
            self.assertFalse(suites.ensure(suite, self.repo, manifest, True, lambda *_: None)["passed"])
            self.assertTrue(cli.referenced_states(manifest)[0]["state"].startswith("FAILED"))
            outcome["passed"] = True
            again = suites.ensure(suite, self.repo, manifest, True, lambda *_: None)
            self.assertTrue(again["passed"] and not again["cache_hit"], "a failure is never a cache hit")
            self.assertEqual(len(runs), 2)
            self.assertTrue(cli.referenced_states(manifest)[0]["state"].startswith("passed"))
            self.assertTrue(suites.ensure(suite, self.repo, manifest, True, lambda *_: None)["cache_hit"])
            self.assertEqual(len(runs), 2)


class HostFastLogTests(unittest.TestCase):
    def test_a_result_after_another_suites_unfinished_line_is_read(self):
        text = "test_catalog (example) ... indirect deletes, xargs: 7 of 7 denied\nindirect deletes, loop: 5 of 5 denied\nok\n"
        self.assertEqual(suites.printed(text, "indirect deletes, "),
                         ["indirect deletes, xargs: 7 of 7 denied", "indirect deletes, loop: 5 of 5 denied"])
        self.assertEqual(suites.printed("ok\n", "indirect deletes, "), [])


class ClientResultTests(Sandbox):
    """A client suite's result counts only for the sources it ran on, and only when it passed."""

    SUITE = clients.ClientSuite("demo-tests", "demo", ("App/",), workflow="Demo CI")
    NEED = clients.Requirement("recorded-demo", "demo", {"demo-tests": ("DemoTests", "DemoTests/testOne")})
    COUNTS = {"classes": {"DemoTests": {"passed": 2, "failed": 0, "skipped": 0}}, "passed": ["DemoTests/testOne", "DemoTests/testTwo"]}

    def setUp(self):
        super().setUp()
        (self.repo / "App").mkdir()
        (self.repo / "App" / "view.swift").write_text("let v = 1\n")
        (self.repo / "Verification").mkdir()
        git(self.repo, "add", "-A")
        git(self.repo, "commit", "-q", "-m", "app")
        for patch in (mock.patch.object(clients, "SUITES", [self.SUITE]),
                      mock.patch.object(clients, "BY_NAME", {"demo-tests": self.SUITE}),
                      mock.patch.object(clients, "requirements", lambda _root: [self.NEED])):
            patch.start()
            self.addCleanup(patch.stop)
        self.said = []

    def obligation(self) -> Result:
        return clients.recorded_suites(self.repo, fingerprint.manifest(self.repo))[0]

    def ran(self, ok=True, counts=None, edit=None) -> bool:
        def run(command, **_):
            out = Path(command[command.index("--out") + 1])
            (out / "demo-report.json").write_text(json.dumps(
                {"ok": ok, "tests": self.COUNTS if counts is None else counts, "elapsedSeconds": 1}))
            if edit:
                edit()
        return clients.record_run("demo-tests", self.repo, self.said.append, run)

    def test_missing_then_recorded_then_stale(self):
        self.assertIn("MISSING", self.obligation().detail)
        self.assertFalse(self.obligation().ok)
        self.assertTrue(self.ran())
        self.assertTrue(self.obligation().ok, self.obligation().detail)
        self.assertEqual(clients.not_passing(self.repo, fingerprint.manifest(self.repo)), [])
        (self.repo / "Sources" / "a.swift").write_text("let a = 2\n")
        self.assertTrue(self.obligation().ok, "a host edit leaves the client's result standing")
        (self.repo / "App" / "view.swift").write_text("let v = 2\n")
        self.assertIn("STALE", self.obligation().detail)
        self.assertFalse(self.obligation().ok)
        self.assertIn("--record-client demo-tests", self.obligation().detail)

    def test_a_pass_travels_with_the_repository_and_a_failure_does_not(self):
        self.ran()
        with mock.patch.dict(os.environ, {"CANTRIP_VERIFY_CACHE": str(self.cache / "another-mac")}):
            self.assertTrue(self.obligation().ok)
        self.ran(ok=False)
        self.assertIn("FAILED", self.obligation().detail)
        self.assertEqual(len((self.repo / clients.RESULTS).read_text().splitlines()), 1)

    def test_a_failure_voids_a_stamp_given_before_it(self):
        self.ran()
        self.stamp_current_sources()
        self.assertEqual(self.call("--check-stamp")[0], 0)
        with mock.patch.object(store, "now_iso", lambda: "2999-01-01T00:00:00Z"):
            self.assertFalse(self.ran(ok=False))
        code, _, err = self.call("--check-stamp")
        self.assertEqual(code, 1)
        self.assertIn("demo-tests", err)

    def test_nothing_ran_a_failed_test_or_moved_sources_is_no_pass(self):
        self.assertFalse(self.ran(counts={"classes": {}, "passed": []}))
        self.assertFalse(self.ran(counts={"classes": {"DemoTests": {"passed": 1, "failed": 1}}, "passed": []}))
        self.assertFalse(self.obligation().ok)
        before = (self.repo / clients.RESULTS).exists()
        self.assertFalse(self.ran(edit=lambda: (self.repo / "App" / "view.swift").write_text("let v = 3\n")))
        self.assertEqual((before, (self.repo / clients.RESULTS).exists()), (False, False))
        self.assertIn("nothing recorded", self.said[-1])

    def test_a_named_test_that_did_not_run_is_noticed(self):
        self.ran(counts=dict(self.COUNTS, passed=["DemoTests/testTwo"]))
        self.assertIn("DemoTests/testOne", self.obligation().detail)

    def test_the_control_is_caught_and_notices_a_check_that_accepts_stale_results(self):
        self.assertTrue(self.obligation().control.caught, self.obligation().control.detail)
        manifest = fingerprint.manifest(self.repo)

        def any_pass_counts(name, names, rows, sha):
            return None if rows and rows[-1].get("passed") else "refused"

        control = clients._control(self.NEED, self.repo, manifest, any_pass_counts)
        self.assertFalse(control.caught)
        self.assertIn("stale", control.detail)

    def test_two_branches_results_merge_without_a_conflict(self):
        (self.repo / ".gitattributes").write_text((ROOT / ".gitattributes").read_text())
        self.ran()
        git(self.repo, "add", "-A")
        git(self.repo, "commit", "-q", "-m", "base")
        git(self.repo, "branch", "-M", "one")
        git(self.repo, "checkout", "-q", "-b", "two")
        for branch, name in (("two", "b.swift"), ("one", "c.swift")):
            git(self.repo, "checkout", "-q", branch)
            (self.repo / "App" / name).write_text("let x = 1\n")
            self.ran()
            git(self.repo, "add", "-A")
            git(self.repo, "commit", "-q", "-m", branch)
        git(self.repo, "rebase", "-q", "two")
        self.assertEqual(len(clients.committed_results(self.repo)), 3)
        self.assertIn("STALE", self.obligation().detail, "nothing has run the combination")

    def ci(self, log="✓ tests/demo.test.ts (3 tests) 5ms", **changed) -> bool:
        head = subprocess.run(["git", "rev-parse", "HEAD"], cwd=self.repo, capture_output=True, text=True).stdout.strip()
        info = dict({"workflowName": "Demo CI", "headSha": head, "status": "completed", "conclusion": "success", "event": "push"}, **changed)

        def gh(_root, *argv):
            return log if "--log" in argv else json.dumps(info)
        driver = clients.cantrip_verify(ROOT)
        with mock.patch.object(clients, "cantrip_verify", lambda _: driver):
            return clients.record_ci("demo-tests", "123", self.repo, self.said.append, gh)

    def test_a_ci_run_counts_only_for_its_own_workflow_verdict_and_sources(self):
        for wrong in ({"workflowName": "Other"}, {"conclusion": "failure"}, {"status": "in_progress", "conclusion": ""},
                      {"event": "pull_request"}, {"log": "no tests"}, {"log": "❯ tests/demo.test.ts (3 tests | 1 failed) 5ms"}):
            self.assertFalse(self.ci(**wrong), wrong)
        self.assertTrue(self.ci(), self.said)
        (self.repo / "App" / "view.swift").write_text("let v = 9\n")
        self.assertFalse(self.ci())
        self.assertIn("STALE", self.said[-1])


class RealClientSuiteTests(unittest.TestCase):
    def test_every_input_is_keyed_and_the_control_is_caught(self):
        result = clients.inputs_complete(ROOT, fingerprint.manifest(ROOT))
        self.assertTrue(result.passed, result.detail)
        self.assertTrue(result.control.caught, result.control.detail)

    def test_every_suite_has_a_feature_and_every_named_class_exists(self):
        features = {f["id"]: f for f in json.loads((ROOT / clients.FEATURE_MAP).read_text())["features"]}
        for suite in clients.SUITES:
            self.assertIn(suite.feature, features)
            self.assertTrue(clients._command_of(suite, ROOT))
        only = [t.split("/", 1)[1] for t in features["ios-client-gate"]["spec"]["onlyTesting"]]
        for requirement in clients.requirements(ROOT):
            for name in requirement.needs.get("ios-tests", ()):
                self.assertTrue(name in only or name.split("/")[0] in only, name)

    def test_without_results_every_client_obligation_fails_and_every_control_is_caught(self):
        with tempfile.TemporaryDirectory() as empty, \
                mock.patch.dict(os.environ, {"CANTRIP_VERIFY_CACHE": empty}), \
                mock.patch.object(clients, "committed_results", lambda _root: []):
            for result in clients.recorded_suites(ROOT, fingerprint.manifest(ROOT)):
                self.assertFalse(result.ok, result.id)
                self.assertTrue(result.control.caught, f"{result.id}: {result.control.detail}")


class FailClosedEvaluationTests(unittest.TestCase):
    def test_without_suite_results_nothing_that_needs_them_passes(self):
        results, _ = cli.evaluate(ROOT, {})
        by_id = {r.id: r for r in results}
        for oid in ("tlc-SSEResyncReplay", "exec-spec-SSEResyncReplay", "trace-sse-broker", "diff-replay-window",
                    "diff-limit-classification", "diff-model-scoped-limits", "diff-relay-decisions", "suite-make-check", "suite-host-fast",
                    "suite-mail-refresh-relaunch", "suite-host-compiles-without-cluster",
                    "suite-fuzz-child-tab-merge", "ledger-coverage"):
            self.assertFalse(by_id[oid].ok, oid)

    def test_one_recording_does_not_break_the_evaluation_of_another(self):
        # Engine decisions alone, with no relay recording: every differential obligation and both
        # probes must still be evaluated (a reused variable once fed these rows to the relay probe).
        repairs = ["reregister", "launchDirectly"]
        cases = [(running, elapsed, tried, since) for running in (False, True) for elapsed in (0, 29, 30, 60)
                 for tried in (0, 1, 2) for since in (0, 20)]
        decisions = [{"hostRunning": running, "elapsed": elapsed, "repairsTried": tried, "sinceLastRepair": since,
                      "repairs": repairs, "action": engine_recovery.next_action(running, elapsed, tried, since, repairs)}
                     for running, elapsed, tried, since in cases]
        by_id = {r.id: r for r in obligations.differential({"artifacts": {"engine_recovery.json": {"decisions": decisions}}})}
        self.assertTrue(by_id["diff-engine-recovery-decisions"].ok, by_id["diff-engine-recovery-decisions"].detail)
        self.assertTrue(by_id["diff-engine-recovery-decisions"].control.caught)
        for oid in ("diff-relay-decisions", "probe-relay-strict-backend", "probe-relay-unknown-tab-claim"):
            self.assertFalse(by_id[oid].ok, oid)

    def test_source_contracts_hold_on_this_checkout_and_catch_their_mutations(self):
        for result in contracts.run_all(ROOT):
            self.assertTrue(result.passed, f"{result.id}: {result.detail}")
            self.assertTrue(result.control.caught, f"{result.id}: {result.control.detail}")


class CIRerunTests(unittest.TestCase):
    def test_obligation_passes_and_its_control_is_caught(self):
        result = obligations.ci_rerun_unassigned(ROOT)
        self.assertTrue(result.passed, result.detail)
        self.assertTrue(result.control.caught, result.control.detail)

    def test_a_rule_that_goes_by_the_conclusion_alone_fails(self):
        source = (ROOT / "Scripts/ci-rerun-unassigned.py").read_text()
        unchanged = "WAIT_MINUTES = (0, 15, 30, 60)"
        for old, new in ((unchanged, unchanged), ('job.get("conclusion") == "cancelled"', 'job.get("conclusion") != "success"'),
                         (unchanged, "WAIT_MINUTES = (0,) * 200")):
            self.assertIn(old, source)
            text = source.replace(old, new)
            if "!=" in new:
                for sign in ("        and not job.get(\"runner_id\")\n", "        and not job.get(\"runner_name\")\n",
                             "        and not job.get(\"steps\")\n", ".startswith(NOT_ACQUIRED)"):
                    self.assertIn(sign, text)
                    text = text.replace(sign, "")
            with tempfile.TemporaryDirectory() as folder:
                root = Path(folder)
                for rel in ("Scripts", "Tests/CIRerunTests"):
                    (root / rel).mkdir(parents=True)
                (root / "Scripts/ci-rerun-unassigned.py").write_text(text)
                rel = "Tests/CIRerunTests/recorded-runs.json"
                (root / rel).write_text((ROOT / rel).read_text())
                self.assertIs(obligations.ci_rerun_unassigned(root).passed, old == new, new)


class DuoSDKSettingsTests(unittest.TestCase):
    def test_flag_follows_the_sdk_and_per_version_pins_lose_it_on_the_next_xcode(self):
        for project in obligations.DUO_PROJECTS:
            text = (ROOT / project).read_text()
            self.assertEqual(duo_sdk_settings.mismatches(text), [], project)
            for sdk in ("iphoneos27.1", "iphoneos27.3", "iphonesimulator27.3", "iphoneos28.0"):
                self.assertIs(duo_sdk_settings.compiles_duo(text, sdk), True, f"{project} {sdk}")
            for sdk in ("iphoneos26.5", "iphonesimulator27.0", "watchos27.3", "macosx27.3"):
                self.assertIs(duo_sdk_settings.compiles_duo(text, sdk), False, f"{project} {sdk}")
            lost = {m["sdk"] for m in duo_sdk_settings.mismatches(duo_sdk_settings.pinned_to_27_1_and_27_2(text))}
            self.assertLessEqual({"iphoneos27.3", "iphonesimulator27.3", "iphoneos28.0"}, lost, project)
            self.assertFalse({"iphoneos27.1", "iphoneos27.2", "iphoneos27.0"} & lost, project)

    def test_obligation_passes_and_its_control_is_caught(self):
        (result,) = obligations.duo_sdk_build_settings(ROOT)
        self.assertTrue(result.passed, result.detail)
        self.assertTrue(result.control.caught, result.control.detail)
        with tempfile.TemporaryDirectory() as empty:
            (missing,) = obligations.duo_sdk_build_settings(Path(empty))
        self.assertFalse(missing.passed)

    def test_two_applicable_conditions_without_inherited_are_not_guessed(self):
        text = ("settings:\n  base:\n"
                '    "SWIFT_ACTIVE_COMPILATION_CONDITIONS[sdk=iphone*]": AGENTGATEWAY_DUO_SDK\n'
                '    "SWIFT_ACTIVE_COMPILATION_CONDITIONS[sdk=iphone*27.0*]": ""\n')
        self.assertIsNone(duo_sdk_settings.compiles_duo(text, "iphoneos27.0"))
        self.assertIs(duo_sdk_settings.compiles_duo(text, "iphoneos27.3"), True)
        self.assertIn("iphoneos27.0", {m["sdk"] for m in duo_sdk_settings.mismatches(text)})

    def test_target_settings_and_other_sections_are_not_read_as_project_settings(self):
        text = ("settings:\n  base:\n    SWIFT_VERSION: \"5.0\"\ntargets:\n  App:\n    settings:\n      base:\n"
                "        DUO_SDK_FLAG: AGENTGATEWAY_DUO_SDK\n")
        self.assertEqual(duo_sdk_settings.base_settings(text), [("SWIFT_VERSION", None, "5.0")])


class ListMergeTests(unittest.TestCase):
    """The verification lists on real git: `gate/checks/verification_lists_merge.py`, and what git can't see."""

    @classmethod
    def setUpClass(cls):
        folder = tempfile.TemporaryDirectory()
        cls.addClassCleanup(folder.cleanup)
        cls.folder = Path(folder.name).resolve()
        list_merge.Repository(ROOT, cls.folder / "start")

    def setUp(self):
        self.repo = copy.copy(self.start())
        self.root = self.repo.root

    def start(self):
        repo = list_merge.Repository.__new__(list_merge.Repository)
        repo.root = self.folder / self.id().rsplit(".", 1)[-1]
        shutil.copytree(self.folder / "start", repo.root)
        return repo

    def test_two_branches_that_each_add_to_every_list_merge_in_either_order(self):
        first, second = list_merge.additions("aa"), list_merge.additions("ab")
        self.repo.branch("one", first)
        self.repo.branch("two", second)
        landed = self.repo.land_both("one", "two")
        self.assertEqual(len(landed), 6)
        self.assertEqual(len(set(landed.values())), 1, landed)
        self.assertFalse(next(iter(landed.values())).startswith("conflict"), landed)
        for path, text in {**first, **second}.items():
            self.assertEqual((self.root / path).read_text(), text)
        self.assertEqual(lists.problems(self.root), [])
        merged, before = ledger.load(self.root), ledger.load(ROOT)
        self.assertEqual(len(merged["obligations"]), len(before["obligations"]) + 6)
        self.assertEqual(len(merged["entries"]), len(before["entries"]) + 2)
        self.assertEqual(len(clients.requirements(self.root)), len(clients.requirements(ROOT)) + 2)
        self.assertLessEqual({"AaXCTests", "AbXCTests"}, set(suites.swift_filter(self.root).split("|")))

    def test_the_same_entry_changed_on_both_sides_stops(self):
        path = list_merge.SHARED
        entry = lists.parse((ROOT / path).read_text())
        # Far apart in the file: without the attribute git takes both.
        self.repo.branch("one", {path: lists.render(dict(entry, title="Another title"))})
        self.repo.branch("two", {path: lists.render(dict(entry, obligations=entry["obligations"] + ["suite-make-check"]))})
        self.assertEqual(set(self.repo.land_both("one", "two").values()), {f"conflict: {path}"})
        # The same new ID with different contents stops too; the same addition on both sides doesn't.
        new = list_merge.additions("same")
        self.repo.branch("three", new)
        self.repo.branch("four", {p: t.replace("works", "still works") for p, t in new.items()})
        self.repo.branch("five", new)
        self.assertTrue(self.repo.land("merge", "three", "four").startswith("conflict: "))
        self.assertFalse(self.repo.land("merge", "three", "five").startswith("conflict"))

    def test_the_obligation_passes_and_fails_without_the_attributes(self):
        result = list_merge.check(checks.Run(ROOT))
        self.assertTrue(result.ok, f"{result.detail} / {result.control.detail}")
        (self.root / ".gitattributes").write_text("")
        broken = list_merge.check(checks.Run(self.root))
        self.assertFalse(broken.passed, broken.detail)

    def test_a_duplicate_id_and_a_damaged_file_fail(self):
        def said(path, text):
            target = self.root / path
            before = target.read_text() if target.exists() else None
            target.write_text(text)
            try:
                return lists.problems(self.root)
            finally:
                target.write_text(before) if before is not None else target.unlink()

        self.assertEqual(lists.problems(self.root), [])
        added = list_merge.additions("twice")
        suite = f"{lists.CHECKS}/suites/suite-twice.json"
        # One branch adds the obligation as a suite, the other as a contract: git sees two files.
        (self.root / suite).write_text(added[suite])
        clash = dict(lists.parse(added[f"{lists.CHECKS}/contracts/contract-twice.json"]), id="suite-twice")
        self.assertTrue(any("has an obligation with this ID too" in p
                            for p in said(f"{lists.CHECKS}/contracts/suite-twice.json", lists.render(clash))))
        copied = f"{lists.LEDGER}/entries/copy.json"
        entry = (self.root / list_merge.SHARED).read_text()
        for path, text, why in (
                (copied, entry, "not the file's name"),
                (copied, entry[:200], "damaged"),
                (copied, "<<<<<<< HEAD\n" + entry, "damaged"),
                (copied, '{"id": "copy", "id": "copy"}', "twice"),
                (copied, '{"id": "copy", "title": "t"}', "has no `refs`"),
                (f"{lists.LEDGER}/entries/copy.txt", entry, "not an entry"),
                (f"{lists.LEDGER}/about.json", "{", "damaged"),
                (lists.OLD_LEDGER, "{}", "one file per entry now")):
            found = said(path, text)
            self.assertTrue(any(why in p for p in found), f"{why}: {found}")
        self.assertEqual(lists.problems(self.root), [])

    def test_the_gate_fails_on_an_id_that_runs_twice_and_on_a_damaged_file(self):
        twice = Result("suite-make-check", "EXISTING SUITE", True, "again")
        with mock.patch.object(checks, "run_all", lambda _run: [twice]), \
                mock.patch.object(obligations, "model_checked", lambda _tlc: []), \
                mock.patch.object(obligations, "release_build_vouched", lambda _root: twice), \
                mock.patch.object(lists, "problems", lambda _root: ["suite-x.json: damaged"]):
            results, _ = cli.evaluate(ROOT, {})
        coverage = next(r for r in results if r.id == "ledger-coverage")
        self.assertFalse(coverage.passed)
        self.assertIn("suite-make-check: two obligations have this ID", coverage.extra["problems"])
        self.assertIn("suite-x.json: damaged", coverage.extra["problems"])
        (self.root / lists.CHECKS / "suites/suite-watch-internet-route.json").write_text("{")
        self.assertRaises(ValueError, suites.swift_filter, self.root)
        self.assertRaises(ValueError, obligations.existing_suites, checks.Run(self.root))

    def test_coverage_is_compared_with_the_lists_at_head(self):
        self.assertEqual(ledger.committed(self.root), ledger.load(self.root))
        (self.root / list_merge.SHARED).unlink()
        self.assertIn("prompt-hidden-until-reopen", {e["id"] for e in ledger.committed(self.root)["entries"]})


class LedgerTests(unittest.TestCase):
    def setUp(self):
        self.ledger = ledger.load(ROOT)
        self.results = {}
        for oid, spec in self.ledger["obligations"].items():
            probe = bool(spec.get("probe"))
            self.results[oid] = Result(oid, spec["tier"], not probe, "synthetic",
                                       None if probe or spec.get("folded") else Control("broken", True), probe=probe)

    def problems(self, book=None, results=None, previous=None):
        return ledger.validate(book or self.ledger, results or self.results, previous)

    def test_seeded_ledger_is_consistent(self):
        self.assertEqual(self.problems(previous=self.ledger), [])
        wanted = {"prompt-hidden-until-reopen", "silent-empty-backend-turn", "individual-quota-phrase-failover",
                  "relay-spoofed-backend-home", "sse-catchup-loss-stale-tabs", "ios-transcript-rows-overlap"}
        self.assertLessEqual(wanted, {e["id"] for e in self.ledger["entries"]})
        for entry in self.ledger["entries"]:
            self.assertTrue(any(self.results[o].control for o in entry["obligations"]), entry["id"])

    def test_an_obligation_that_did_not_run_or_failed_fails_the_ledger(self):
        missing = dict(self.results)
        del missing["trace-sse-broker"]
        self.assertTrue(any("trace-sse-broker: in the ledger but did not run" in p for p in self.problems(results=missing)))
        failed = dict(self.results, **{"diff-replay-window": Result("diff-replay-window", "DIFFERENTIAL", False, "3 differ",
                                                                    Control("broken", True))})
        self.assertTrue(any(p.startswith("diff-replay-window: FAILED") for p in self.problems(results=failed)))

    def test_a_missed_or_missing_negative_control_fails_the_ledger(self):
        missed = dict(self.results, **{"trace-sse-broker": Result("trace-sse-broker", "TRACE CONFORMANCE", True, "ok",
                                                                  Control("injected step", False, "accepted"))})
        self.assertTrue(any("negative control not caught" in p for p in self.problems(results=missed)))
        none = dict(self.results, **{"trace-sse-broker": Result("trace-sse-broker", "TRACE CONFORMANCE", True, "ok")})
        self.assertTrue(any("needs a negative control" in p for p in self.problems(results=none)))

    def test_fixed_entry_needs_real_code_coverage(self):
        book = copy.deepcopy(self.ledger)
        entry = next(e for e in book["entries"] if e["id"] == "sse-catchup-loss-stale-tabs")
        entry["obligations"] = ["tlc-SSEResyncReplay", "contract-sse-no-gapped-replay"]
        self.assertTrue(any("marked fixed without an obligation that executes real code" in p for p in self.problems(book)))

    def test_unresolved_entry_needs_evidence(self):
        book = copy.deepcopy(self.ledger)
        book["unresolved_failures"] = [u for u in book["unresolved_failures"] if u.get("entry") != "ios-transcript-rows-overlap"]
        self.assertTrue(any("ios-transcript-rows-overlap: unresolved, but no unresolved_failures item" in p
                            for p in self.problems(book)))

    def test_a_probe_that_starts_passing_fails_until_the_ledger_is_updated(self):
        closed = dict(self.results, **{"probe-relay-strict-backend": Result(
            "probe-relay-strict-backend", "DIFFERENTIAL", True, "strict rule holds", probe=True)})
        self.assertTrue(any("probe of an open gap now passes" in p for p in self.problems(results=closed)))

    def test_coverage_dropped_since_the_last_commit_fails(self):
        book = copy.deepcopy(self.ledger)
        del book["obligations"]["fixture-stale-tab-catchup"]
        entry = next(e for e in book["entries"] if e["id"] == "sse-catchup-loss-stale-tabs")
        entry["obligations"].remove("fixture-stale-tab-catchup")
        results = {k: v for k, v in self.results.items() if k != "fixture-stale-tab-catchup"}
        found = self.problems(book, results, previous=self.ledger)
        self.assertTrue(any("was in the committed ledger and is gone" in p for p in found), found)
        self.assertTrue(any("lost obligation fixture-stale-tab-catchup" in p for p in found), found)
        book["retired"] = [{"id": "fixture-stale-tab-catchup", "reason": "replaced by a recorded trace"}]
        self.assertEqual(self.problems(book, results, previous=self.ledger), [])

    def test_the_ledgers_own_control_is_caught(self):
        result = ledger.coverage_result(self.ledger, self.results, self.ledger)
        self.assertTrue(result.passed, result.detail)
        self.assertTrue(result.control.caught, result.control.detail)

    def test_render_lists_every_seeded_bug_and_the_unresolved_ones(self):
        text = ledger.render(self.ledger, self.results, [])
        for entry in self.ledger["entries"]:
            self.assertIn(entry["id"], text)
        self.assertIn("unresolved_failures", text)
        self.assertIn("relay-backend-without-registry-backing", text)
        self.assertIn("relay-unknown-tab-keeps-claim", text)


if __name__ == "__main__":
    unittest.main()
