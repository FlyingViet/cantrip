import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import run
from fixtures import SCRATCH, grade, materialize
from report import scoreboard


class PilotTests(unittest.TestCase):
    def test_scope_and_empty_success_do_not_pass(self):
        SCRATCH.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=SCRATCH) as tmp:
            case = run.CASES[0]
            work = materialize(Path(tmp), case, git=False)
            (work / "app.py").write_text("raise SystemExit(0)\n")
            self.assertIn("invalid-worker-output", grade(work, case))
            (work / "app.py").write_text(case.fix["app.py"])
            (work / "check.py").write_text("pass\n")
            self.assertEqual(grade(work, case), ["scope"])

    def test_interrupted_pair_resumes_once_and_no_smoke_leakage(self):
        calls = []
        order = [f"{c.name}/{trial}/{arm}" for c, trial, arm in run.schedule()]
        meta = dict(order=order, model="fixture", effort="medium", codex="offline", seconds=1)

        def attempt(case, trial, arm):
            calls.append((case.name, trial, arm))
            if len(calls) == 4:
                raise RuntimeError("quota")
            passed = trial != 1 or arm != "native"
            return dict(passed=passed, gates=["passed"] if arm == "cantrip" else [], task=case.name,
                        failures=[] if passed else ["hidden-1"], tools=1, ms=1000,
                        status="complete", arm=arm, trial=trial, interventions=0)

        with tempfile.TemporaryDirectory() as tmp, patch.object(run, "preflight"), \
                patch.object(run, "metadata", return_value=meta), patch.object(run, "attempt", attempt), \
                patch("builtins.print"):
            path = Path(tmp) / "result.json"
            with self.assertRaisesRegex(RuntimeError, "quota"):
                run.run("run", path)
            interrupted = json.loads(path.read_text())
            self.assertEqual(len(interrupted["rows"]), 1)
            self.assertIn("Incomplete", scoreboard(interrupted))
            run.run("run", path)
            run.run("run", path)
            state = json.loads(path.read_text())
            self.assertEqual(len(calls), 123)
            self.assertEqual(calls[3], calls[4])
            self.assertEqual(len(state["rows"]), 120)
            report = scoreboard(state)
            self.assertIn("0/20 (0.0%) | 20/20 (100.0%)", report)
            self.assertIn("Cantrip alone passed 20, native alone passed 0, both passed 40, both failed 0", report)
            self.assertIn("Δ +33.33 pp", report)
            self.assertIn("Verified per agent-hour Δ +1200.00", report)
            self.assertIn("Unavailable", report)
            state["rows"].append(state["rows"][0])
            with self.assertRaisesRegex(ValueError, "Duplicate"):
                scoreboard(state)
            with patch.object(run, "metadata", return_value=dict(meta, model="changed")):
                with self.assertRaisesRegex(RuntimeError, "environment changed"):
                    run.run("run", path)

    def test_unverified_quota_stops_before_scoring(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(run.subprocess, "run") as cli, \
                patch.object(run, "account", return_value=({}, [])):
            root = Path(tmp)
            (root / "codex").mkdir()
            cli.return_value = run.subprocess.CompletedProcess([], 0, b"Logged in using ChatGPT", b"")
            with self.assertRaisesRegex(RuntimeError, "unverifiable"):
                run.subscription(root, {})


if __name__ == "__main__":
    unittest.main()
