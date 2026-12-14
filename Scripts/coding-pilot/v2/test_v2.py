"""Offline protocol, study design and analysis tests. No subscriptions or app-server launches."""

import contextlib
import io
import json
import tempfile
import unittest
from collections import Counter
from pathlib import Path
from unittest.mock import patch

import benchmark as b
from analysis import paired, report, scoreboard


def synthetic(task, trial, arm):
    return dict(task=task.name, trial=trial, arm=arm, turns=[], tools=1, status="complete", gates=[] if arm == "native"
                else ["passed"], claimed=True, failures=[], passed=True, preFailures=[], ms=1000,
                input=100, cached=90, output=30, requests=0, interventions=0, repairs=0)


def config():
    return {"order": [f"{t.name}/{n}/{a}" for t, n, a in b.schedule()], "model": "offline",
            "effort": "test", "codex": "none", "seconds": 150,
            "design": {t.name: dict(holdout=t.holdout, scenario=t.scenario) for t in b.TASKS}}


class V2Tests(unittest.TestCase):
    def test_design_and_holdout(self):
        order = list(b.schedule())
        self.assertEqual(len(set(order)), 450)
        self.assertEqual(len({b.pilot.encoded(t.plan()) for t in b.TASKS}), 50)
        self.assertFalse(any(t.holdout for t, _, _ in order[:360]))
        self.assertTrue(all(t.holdout for t, _, _ in order[360:]))
        self.assertNotIn(b.SMOKE.family, {t.family for t in b.TASKS})
        permutations = Counter(tuple(a for _, _, a in order[i:i+3]) for i in range(0, len(order), 3))
        self.assertEqual(list(permutations.values()), [25]*6)
        for task in b.TASKS:
            for arm in b.ARMS:
                self.assertEqual({i % 3 for i, (t, _, a) in enumerate(order) if (t, a) == (task, arm)}, {0, 1, 2})

    def test_interruption_preserves_grades_and_quota_failures_are_unscored(self):
        calls = []
        def attempt(*args):
            calls.append(args)
            if len(calls) == 5:
                raise RuntimeError("quota")
            return synthetic(*args)
        with tempfile.TemporaryDirectory() as folder, patch.object(b, "preflight"), \
                patch.object(b, "metadata", side_effect=config), patch.object(b, "attempt", side_effect=attempt), \
                contextlib.redirect_stdout(io.StringIO()):
            path = Path(folder) / "checkpoint.json"
            with self.assertRaisesRegex(RuntimeError, "quota"):
                b.run("run", path)
            partial = json.loads(path.read_text())
            self.assertEqual((len(partial["rows"]), len(partial["infra"])), (1, 1))
            self.assertIn("Incomplete", report(partial))
            partial["pending"] = "unfinished"
            b.pilot.save(path, partial)
            with self.assertRaisesRegex(RuntimeError, "Unfinished"):
                b.run("run", path)
            partial.pop("pending")
            partial["rows"][0]["trial"] = 42
            with self.assertRaisesRegex(RuntimeError, "order"):
                b.validate(partial, config())

    def test_whole_task_bootstrap_no_token_double_count_and_false_success(self):
        rows = [synthetic(*entry) for entry in b.schedule()]
        for row in rows:
            if row["arm"] == "improved":
                row.update(ms=2000, repairs=1, gates=["failed", "passed"], preFailures=["hidden-1"])
            elif row["arm"] == "original":
                row.update(passed=False, failures=["hidden-1"], preFailures=["hidden-1"])
        diff = paired(rows, "original", draws=30)
        self.assertEqual(diff[0], (100, 100, 100))
        self.assertEqual(diff[1], (1, 1, 1))
        new = scoreboard([r for r in rows if r["arm"] == "improved"])
        self.assertEqual(new["Reported tokens per verified"], "130")
        self.assertEqual(new["Initially wrong → verified / repaired"], "150/150 (100.0%)")
        old = scoreboard([r for r in rows if r["arm"] == "original"])
        self.assertEqual(old["False DONE / explicit DONE"], "150/150 (100.0%)")
        state = dict(config=config(), rows=rows, smoke=[synthetic(b.SMOKE, 0, a) for a in b.ARMS], infra=[])
        self.assertIn("Untouched holdout", report(state))


if __name__ == "__main__":
    unittest.main()
