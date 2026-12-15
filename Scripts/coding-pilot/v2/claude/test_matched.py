"""Deterministic, offline protocol tests. No Claude or Codex processes."""

import contextlib
import io
import json
import tempfile
import unittest
from collections import Counter
from pathlib import Path
from unittest.mock import patch

import matched as m
import results


def config():
    return dict(provider="claude.ai", model=m.client.MODEL, effort="medium", seconds=150, version="offline",
                cli="fixture", bundles={k: {"commit": v} for k, v in m.PINS.items()}, originalPause=m.PAUSE_SHA,
                order=[m.key(*e) for e in m.PLAN])


def row(t, n, a, *_):
    return dict(task=t.name, trial=n, arm=a, turns=[{}, {}], gates=[] if a == "native" else ["passed"],
                status="complete", passed=True, tools=1, requests=0, interventions=0, ms=1000,
                failures=[], preFailures=[], repairs=0, claimed=True, input=20, output=4, cached=10)


class MatchedTests(unittest.TestCase):
    def test_first_triple_is_counted_exactly_once_and_resume_stops_at_75(self):
        with tempfile.TemporaryDirectory() as d, patch.object(m, "STATE", Path(d) / "study.json"), \
                patch.object(m, "meta", return_value=config()), patch.object(m, "controls"), \
                patch.object(m, "attempt", side_effect=row) as attempts, contextlib.redirect_stdout(io.StringIO()):
            m.run("smoke", None)
            self.assertEqual(attempts.call_count, 3)
            self.assertIn("Incomplete", results.report(json.loads(m.STATE.read_text())))
            m.run("run", None)
            m.run("run", None)
            saved = json.loads(m.STATE.read_text())
            self.assertEqual(attempts.call_count, 75)
            blocks = Counter((r["task"], r["trial"]) for r in saved["rows"])
            self.assertEqual(len(blocks), 25)
            self.assertEqual(set(blocks.values()), {3})
            self.assertEqual(len({(r["task"], r["trial"], r["arm"]) for r in saved["rows"]}), 75)
            self.assertTrue(all(r["task"].startswith(("coalescer-", "checkpoint-")) for r in saved["rows"]))
            text = results.report(saved)
            self.assertIn("25/25 (100.0%)", text)
            self.assertIn("10/10 (100.0%)", text)
            saved["config"]["provider"] = "openai"
            with self.assertRaises(ValueError):
                results.report(saved)

    def test_stop_before_subscription_inference(self):
        limits = dict(five_hour={"utilization": 44}, seven_day={"utilization": 13},
                      spend={"enabled": False}, extra_usage={"is_enabled": False, "credits_can_pay": "no"})
        usage = dict(subscription_type="max", rate_limits_available=True, rate_limits=limits)
        self.assertEqual(m.client.validate_quota(usage), [44, 13])
        for invalid in [dict(seven_day=None), dict(five_hour={"utilization": 95}),
                        dict(seven_day_sonnet={"utilization": 96}), dict(limits=[{"percent_precise": 95.5}]),
                        dict(extra_usage={"is_enabled": True}), dict(spend={"enabled": True})]:
            with self.assertRaises(RuntimeError):
                m.client.validate_quota({**usage, "rate_limits": {**limits, **invalid}})
        with self.assertRaises(RuntimeError):
            m.client.validate_quota({})

    def test_fixture_scope_and_event_attestation(self):
        with tempfile.TemporaryDirectory() as d:
            w = Path(d).resolve()
            (w / "app.py").write_text("fixed")
            (w / "engine.py").symlink_to(w / "app.py")
            for path in ["app.py", "engine.py", "../other", ".cantrip/accept", "AGENTS.md"]:
                with self.assertRaises(ValueError):
                    m.tools.call(w, "write", dict(path=path, content="bad"))
            with self.assertRaises(ValueError):
                m.tools.call(w, "read", dict(path="../other"))
            self.assertEqual((w / "app.py").read_text(), "fixed")
        events = m.client.Events()
        with self.assertRaises(RuntimeError):
            events.update(dict(type="system", subtype="init", model=m.client.MODEL, permissionMode="dontAsk",
                               tools=["Bash"]))
        with self.assertRaises(RuntimeError):
            events.update(dict(type="assistant", message={"model": "other"}))
        with self.assertRaises(RuntimeError):
            events.update(dict(type="rate_limit_event", rate_limit_info={"isUsingOverage": True}))


if __name__ == "__main__":
    unittest.main()
