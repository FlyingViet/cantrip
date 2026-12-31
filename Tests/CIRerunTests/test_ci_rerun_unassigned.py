"""Which CI jobs are re-run automatically: only those that never got a runner.

recorded-runs.json holds six real run attempts from the public GitHub API, cut down to the fields
the rule reads."""

import copy
import importlib.util
import json
import re
import sys
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("ci_rerun_unassigned", ROOT / "Scripts/ci-rerun-unassigned.py")
rerun = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = rerun
SPEC.loader.exec_module(rerun)

HOST, MERGE, LINT = "macOS Host Verification", "macOS Child-Tab Merge Verification", "Linter & Parity (make check)"
RECORDED = {(r["run"]["id"], r["run"]["run_attempt"]): r
            for r in json.loads((Path(__file__).parent / "recorded-runs.json").read_text())}
LATER = datetime(2027, 1, 1, tzinfo=timezone.utc)


def recorded(run_id, attempt):
    return copy.deepcopy(RECORDED[(run_id, attempt)])


def names(jobs):
    return sorted(job["name"] for job in jobs)


def plan_of(entry, now=LATER):
    return rerun.plan(entry["run"], entry["jobs"], entry["annotations"], now)


class SelectionTests(unittest.TestCase):
    def selected(self, entry):
        return names(rerun.selected(entry["jobs"], entry["annotations"]))

    def test_recorded_runs(self):
        for key, want in {(51084841465, 1): [MERGE, HOST], (51116675527, 1): [HOST], (51116675527, 2): [MERGE, HOST],
                          (51131220860, 4): [MERGE], (50882475691, 1): [], (50871126757, 1): []}.items():
            self.assertEqual(self.selected(recorded(*key)), want, key)

    def test_every_sign_is_needed(self):
        def broken(**changes):
            entry = recorded(51116675527, 1)
            job = next(j for j in entry["jobs"] if j["name"] == HOST)
            entry["annotations"][str(job["id"])] = changes.pop("annotations", entry["annotations"][str(job["id"])])
            job.update(changes)
            return self.selected(entry)

        def failure(text):
            return [{"annotation_level": "failure", "message": text}]

        self.assertEqual(broken(), [HOST])
        for changes in (
            {"annotations": failure("The run was canceled by a person.")},
            {"annotations": failure("Canceling since a higher priority waiting request for cantrip-ci-refs/heads/main exists")},
            {"annotations": failure("The job has exceeded the maximum execution time of 25m0s")},
            {"annotations": []},
            {"annotations": [{"annotation_level": "notice", "message": rerun.NOT_ACQUIRED}]},
            {"runner_id": 1000001558}, {"runner_name": "GitHub Actions 1000001558"},
            {"steps": [{"name": "Set up job", "conclusion": "success"}]},
            {"conclusion": "failure"}, {"conclusion": "timed_out"}, {"status": "in_progress", "conclusion": None},
            {"labels": ["self-hosted", "macOS"]},
        ):
            self.assertEqual(broken(**changes), [], changes)


class PlanTests(unittest.TestCase):
    def test_failed_jobs_endpoint_only_when_nothing_really_failed(self):
        both = plan_of(recorded(51084841465, 1))
        self.assertEqual((both.action, names(both.jobs)), ("rerun-failed-jobs", [MERGE, HOST]))
        mixed = plan_of(recorded(51116675527, 1))
        self.assertEqual((mixed.action, names(mixed.jobs)), ("rerun-job", [HOST]))

    def test_two_unassigned_jobs_beside_a_real_failure_go_one_at_a_time(self):
        entry = recorded(51084841465, 1)
        next(j for j in entry["jobs"] if j["name"] == LINT)["conclusion"] = "failure"
        decision = plan_of(entry)
        self.assertEqual((decision.action, len(decision.jobs)), ("rerun-job", 1))

    def test_a_real_failure_still_counts_when_a_later_attempt_does_not_list_it(self):
        first, second = recorded(51116675527, 1), recorded(51116675527, 2)
        for number, entry in ((1, first), (2, second)):
            for job in entry["jobs"]:
                job["run_attempt"] = number
        jobs = first["jobs"] + [j for j in second["jobs"] if j["name"] == HOST]
        latest = rerun.latest_results(jobs, 2)
        decision = rerun.plan(second["run"], latest, {**first["annotations"], **second["annotations"]}, LATER)
        self.assertEqual((decision.action, names(decision.jobs)), ("rerun-job", [HOST]))
        self.assertEqual({j["name"]: j["run_attempt"] for j in latest}, {HOST: 2, MERGE: 1, LINT: 1})

    def test_results_that_stand(self):
        self.assertEqual(plan_of(recorded(50882475691, 1)).action, "none")  # the linter failed
        cancelled = recorded(51084841465, 1)
        cancelled["run"]["conclusion"] = "cancelled"  # by a person or a newer run
        self.assertEqual(plan_of(cancelled).action, "none")

    def test_a_long_shortage_stops_after_four_re_runs(self):
        entry, now, waits = recorded(51084841465, 1), LATER, []
        for _ in range(50):
            entry["run"]["updated_at"] = now.isoformat()
            start = now
            while plan_of(entry, now).action == "wait":
                now += timedelta(minutes=1)
            if not plan_of(entry, now).action.startswith("rerun"):
                break
            waits.append((now - start).total_seconds() / 60)
            entry["run"]["run_attempt"] += 1
        self.assertEqual(waits, [0, 15, 30, 60])
        self.assertIn("the run stays red", plan_of(entry, now).reason)


class MainTests(unittest.TestCase):
    def run_main(self, entry, runs, *argv, refuse=False):
        """(exit code, POSTs) of main() against a stand-in for the GitHub API."""
        posts = []

        def api(path, method="GET"):
            if method == "POST":
                posts.append(path)
                if refuse:
                    raise RuntimeError("HTTP 403")
                return None
            if "/workflows/" in path:
                # A page is 50 runs, newest first, filtered like the real API.
                page = [r for r in runs if f"&event={r['event']}&" in path or "&event=" not in path]
                return {"workflow_runs": sorted(page, key=lambda r: r["created_at"], reverse=True)[:50]}
            if "/annotations" in path:
                return entry["annotations"][path.split("/")[-2]]
            if "/jobs?" in path:
                return {"jobs": [dict(j, run_attempt=entry["run"]["run_attempt"]) for j in entry["jobs"]]}
            return entry["run"]

        with mock.patch.object(rerun, "api", api), mock.patch.object(rerun, "say"):
            return rerun.main(list(argv)), posts

    def listed(self, entry):
        return dict(entry["run"], head_repository={"full_name": rerun.REPO})

    def test_starts_the_re_run_only_with_apply(self):
        both, mixed = recorded(51084841465, 1), recorded(51116675527, 1)
        self.assertEqual(self.run_main(both, [self.listed(both)]), (0, []))
        self.assertEqual(self.run_main(both, [self.listed(both)], "--apply"),
                         (0, ["repos/FlyingViet/cantrip/actions/runs/51084841465/rerun-failed-jobs"]))
        self.assertEqual(self.run_main(mixed, [self.listed(mixed)], "--apply"),
                         (0, ["repos/FlyingViet/cantrip/actions/jobs/157851109772/rerun"]))
        self.assertEqual(self.run_main(both, [self.listed(both)], "--apply", refuse=True)[0], 1)

    def test_nothing_starts_while_another_run_on_main_is_active(self):
        entry = recorded(51084841465, 1)
        for status in ("queued", "pending", "in_progress", "waiting", "requested"):
            older = dict(self.listed(entry), id=1, status=status, created_at="2026-12-01T00:00:00Z")
            self.assertEqual(self.run_main(entry, [self.listed(entry), older], "--apply"), (0, []), status)

    def test_pull_requests_and_forks_are_never_mains_newest_run(self):
        entry = recorded(51084841465, 1)
        ours = self.listed(entry)
        newer = {"id": 9, "created_at": "2027-01-01T00:00:00Z", "status": "in_progress"}
        pull = dict(ours, event="pull_request", **newer)
        fork = dict(ours, **{**newer, "id": 10, "head_repository": {"full_name": "someone/cantrip"}})
        newest, active = rerun.newest_main_run([pull, fork, ours])
        self.assertEqual((newest["id"], active), (51084841465, []))


    def test_a_fork_cannot_crowd_out_mains_runs(self):
        entry = recorded(51084841465, 1)
        crowd = [dict(self.listed(entry), id=n, event="pull_request", created_at="2027-01-01T00:00:00Z") for n in range(60)]
        self.assertEqual(len(self.run_main(entry, crowd + [self.listed(entry)], "--apply")[1]), 1)


class WorkflowTests(unittest.TestCase):
    def setUp(self):
        self.text = (ROOT / ".github/workflows/ci-rerun-unassigned.yml").read_text()

    def test_token_and_code_stay_mains(self):
        self.assertIn("\npermissions: {}\n", self.text)
        block = self.text.split("    permissions:\n", 1)[1].split("    steps:", 1)[0]
        self.assertEqual([line.split("#")[0].strip() for line in block.splitlines()],
                         ["actions: write", "checks: read", "contents: read"])
        self.assertIn("          ref: main\n", self.text)
        self.assertIn("persist-credentials: false", self.text)
        self.assertEqual(self.text.count("${{"), 1)  # the token; no text from the finished run
        self.assertNotIn("self-hosted", self.text)
        self.assertIn("github.event.workflow_run.head_repository.full_name == github.repository", self.text)

    def test_ci_keeps_both_macos_jobs_required(self):
        ci = (ROOT / ".github/workflows/ci.yml").read_text()
        self.assertIn('workflows: ["Cantrip CI"]', self.text)
        self.assertTrue(ci.startswith("name: Cantrip CI\n"))
        for name in (HOST, MERGE):
            self.assertIn(f"    name: {name}\n    runs-on: macos-latest\n", ci)
        self.assertNotIn("continue-on-error", ci)

    def test_ci_runs_every_swift_test_once(self):
        """The two-device tests have their own job: both jobs read one list, and it names only suites that exist."""
        ci = (ROOT / ".github/workflows/ci.yml").read_text()
        self.assertEqual([line.split("run: ", 1)[1] for line in ci.splitlines() if "run: swift test" in line],
                         ['swift test --skip "$TWO_DEVICE_SUITES"', 'swift test --filter "$TWO_DEVICE_SUITES"'])
        self.assertEqual(ci.count("TWO_DEVICE_SUITES:"), 1)
        names = re.search(r'^  TWO_DEVICE_SUITES: "\((\w+(?:\|\w+)*)\)XCTests"$', ci, re.M).group(1).split("|")
        sources = [f.read_text() for f in (ROOT / "Tests/ClusterHostTests").glob("*.swift")]
        for name in names:
            self.assertEqual(sum(f"class {name}XCTests:" in s for s in sources), 1, name)
        # Whatever starts a second device runs there.
        parents = dict(m for s in sources for m in re.findall(r"^(?:final )?class (\w+): (\w+)", s, re.M))
        driven, found = {"TwoDevicesTestCase"}, 0
        while found != len(driven):  # Also through a class in between.
            found = len(driven)
            driven |= {c for c, p in parents.items() if p in driven}
        shared = {c for c in driven if c in parents.values()}
        self.assertFalse({c for c in shared if c.endswith("XCTests")}, "a suite others inherit from runs twice")
        driven -= shared
        self.assertIn("ClusterVotersTwoDevicesXCTests", driven)
        driven.discard("ServiceDemoHost")  # Skips itself: only started by hand.
        self.assertGreaterEqual(len(driven), 2)
        self.assertEqual(driven - {f"{name}XCTests" for name in names}, set())


if __name__ == "__main__":
    unittest.main()
