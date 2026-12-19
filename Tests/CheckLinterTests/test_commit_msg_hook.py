"""The commit-msg hook rejects email addresses with the same rule as the privacy scan."""
import importlib.machinery
import importlib.util
import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
HOOK = ROOT / "Scripts" / "git-hooks" / "commit-msg"
SCANNER = Path("~/.cache/Cantrip/scrub/privacy_scan.py").expanduser()


def load_hook():
    loader = importlib.machinery.SourceFileLoader("commit_msg_hook", str(HOOK))
    spec = importlib.util.spec_from_loader("commit_msg_hook", loader)
    module = importlib.util.module_from_spec(spec)
    loader.exec_module(module)
    return module


# Built at runtime so the repository itself never contains an address the privacy scan rejects.
ANTHROPIC = "noreply" + "@" + "anthropic.com"
OPENAI = "noreply" + "@" + "openai.com"


class CommitMsgHookTests(unittest.TestCase):
    def setUp(self):
        self.hook = load_hook()

    def test_rejects_backend_trailers_and_accepts_clean_ones(self):
        bad = f"Fix it\n\nCo-Authored-By: Claude Opus 5.5 <{ANTHROPIC}>\n"
        self.assertEqual(self.hook.findings(bad), [(3, ANTHROPIC)])
        self.assertEqual(self.hook.findings(f"Fix\n\nCo-authored-by: Codex <{OPENAI}>")[0][1], OPENAI)
        self.assertEqual(self.hook.findings("Fix\n\nCo-Authored-By: Claude Opus 5.5\n"), [])
        self.assertEqual(self.hook.findings("Fix\n\nCo-authored-by: Someone <1+someone@users.noreply.github.com>"), [])
        self.assertEqual(self.hook.findings("Docs use user@example.com"), [])
        self.assertEqual(self.hook.findings(f"# comment {ANTHROPIC}\nclean"), [])

    def test_hook_exit_codes_and_message(self):
        with tempfile.NamedTemporaryFile("w", suffix=".txt", delete=False) as handle:
            handle.write(f"Fix\n\nCo-Authored-By: Claude <{ANTHROPIC}>\n")
        try:
            proc = subprocess.run([sys.executable, str(HOOK), handle.name], capture_output=True, text=True)
            self.assertEqual(proc.returncode, 1)
            self.assertIn(ANTHROPIC, proc.stderr)
            self.assertIn("privacy scan", proc.stderr)
        finally:
            os.unlink(handle.name)
        proc = subprocess.run([sys.executable, str(HOOK), "--check", "-"], input="Clean message\n", capture_output=True, text=True)
        self.assertEqual(proc.returncode, 0)

    @unittest.skipUnless(SCANNER.exists(), "privacy scanner not installed on this Mac")
    def test_same_email_rule_as_privacy_scan(self):
        text = SCANNER.read_text(encoding="utf-8")
        pattern = re.search(r'\(r"(\[A-Za-z0-9\._%\+-\]\+@[^"]+)", "email address"\)', text)
        self.assertIsNotNone(pattern, "privacy scan's email pattern not found")
        self.assertEqual(pattern.group(1), self.hook.EMAIL.pattern)
        for suffix in self.hook.ALLOWED_SUFFIXES:
            self.assertIn(f'endswith("{suffix}")', text)


if __name__ == "__main__":
    unittest.main()
