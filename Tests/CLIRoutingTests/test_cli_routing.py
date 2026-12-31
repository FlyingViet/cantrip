"""The cantrip script sends the app's own commands to the app and everything else to an agent as a question."""
import importlib.machinery
import importlib.util
import os
import re
import sys
import unittest

sys.dont_write_bytecode = True  # the script has no .py name; keep Scripts/ free of caches

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))


def load_script():
    path = os.path.join(ROOT, "Scripts", "cantrip")
    loader = importlib.machinery.SourceFileLoader("cantrip_script", path)
    spec = importlib.util.spec_from_loader("cantrip_script", loader)
    module = importlib.util.module_from_spec(spec)
    loader.exec_module(module)
    return module


class CLIRoutingTests(unittest.TestCase):
    cli = load_script()

    def routed(self, *args):
        return self.cli.is_host_command(list(args))

    def test_every_app_command_is_routed(self):
        with open(os.path.join(ROOT, "Sources", "Cantrip", "CantripCLI.swift")) as f:
            source = f.read()
        commands = set(re.findall(r'"([a-z-]+)"', re.search(r"static let commands: Set<String> = \[([^\]]+)\]", source).group(1)))
        self.assertTrue(commands)
        for command in sorted(commands):
            self.assertTrue(self.routed(command), f"`cantrip {command}` must reach the app, not an agent")

    def test_every_dispatched_command_is_listed(self):
        """A command `CantripCLI.run` handles but `commands` leaves out never runs: the app binary
        opens its window instead (how `schedule` shipped unreachable)."""
        with open(os.path.join(ROOT, "Sources", "Cantrip", "CantripCLI.swift")) as f:
            source = f.read()
        listed = set(re.findall(r'"([a-z-]+)"', re.search(r"static let commands: Set<String> = \[([^\]]+)\]", source).group(1)))
        dispatch = source[source.index("static func run("):source.index("default: print(usage)")]
        handled = {name for line in re.findall(r"^\s*case (\"[^:]+):", dispatch, re.M) for name in re.findall(r'"([a-z-]+)"', line)}
        self.assertTrue(handled)
        self.assertEqual(handled - listed, set(), "handled by CantripCLI.run but not in CantripCLI.commands")

    def test_documented_commands_reach_the_app(self):
        for action in ["route", "ssh", "scp", "rsync"]:
            self.assertTrue(self.routed("fleet", action, "worker"))
        for args in [["cluster", "status"], ["cluster", "approve", "ab12cd34"], ["cluster", "drain", "nas"],
                     ["cluster", "hold", "add", "--scope", "cluster"], ["cluster", "--json"],
                     ["cluster", "join", "https://desk-a.example.ts.net"], ["cluster", "leave"], ["cluster", "service", "list"],
                     ["cluster", "upgrade"], ["cluster", "upgrade", "--device", "desk-b"], ["cluster", "upgrade", "pause"],
                     ["cluster", "auto-place"], ["cluster", "auto-place", "on"], ["cluster", "memory", "--json"],
                     ["cluster", "standby", "desk-b"], ["cluster", "promote"], ["cluster", "snapshot", "show", "s1"],
                     ["cluster", "voters"], ["cluster", "voters", "add", "desk-b", "witness-a"],
                     ["cluster", "home-copy"], ["cluster", "home-copy", "on"], ["cluster", "share-tools", "notes"],
                     ["cluster", "measure"], ["cluster", "measure", "--since", "2:desk-a"]]:
            self.assertTrue(self.routed(*args), args)
        self.assertFalse(self.routed("cluster", "of", "macs", "or", "one?"), "a question about clusters stays a question")
        for args in [["privacy", "report"], ["privacy", "report", "--days", "14"], ["privacy", "test", "hello"],
                     ["muse", "feeds"], ["muse", "log", "5"], ["handoffs", "--days", "7"], ["handoffs"],
                     ["handoffs", "fork", "8C1E3F7A-0B7E-4C4B-9F0E-2D7B6A1C5E90"],
                     ["sim", "acquire", "--device", "iPhone"], ["sim", "release"],
                     ["sim", "watch", "--udid", "UDID", "--out", "/tmp/w", "--", "true"],
                     ["sim", "watch", "start", "--udid", "UDID", "--out", "/tmp/w"],
                     ["sim", "watch", "stop", "--out", "/tmp/w"],
                     ["sim", "watch", "analyze", "--out", "/tmp/w"],
                     ["api", "key", "new"], ["api", "--json"],
                     ["weather", "Portland, OR"], ["build-queue", "run"], ["seed-worktree", "/tmp/x"],
                     ["tab", "list"], ["tab", "steer", "ABCDEF12", "focus on tests"],
                     ["tab", "notes", "ABCDEF12"], ["tab", "notes", "ABCDEF12", "--json"],
                     ["tab", "pause", "ABCDEF12", "--reason", "reprioritizing"], ["tab", "resume", "ABCDEF12"],
                     ["action", "list"], ["action", "status", "12345678"], ["action", "propose", "--payload", "{}"],
                     ["action", "cancel", "12345678"], ["action", "approve", "12345678"],
                     ["trigger", "list"], ["trigger", "add", "--payload", "{}"], ["trigger", "remove", "12345678"],
                     ["trigger", "test", "12345678"], ["trigger", "enable", "12345678"], ["trigger", "disable", "12345678"],
                     ["artifact", "attach", "--run", "run-1", "--metric", "fps=60"],
                     ["runs", "list"], ["runs", "list", "--json"], ["runs", "compare", "run-a", "run-b"],
                     ["lease", "gate", "status"], ["lease", "gate", "set", "--min-free-ram-gb", "4"],
                     ["mascot", "list"], ["mascot", "name", "Pip"], ["mascot", "use", "default"],
                     ["mcp", "list"], ["mcp", "bitwarden-auth", "set"],
                     ["mcp", "bitwarden-auth", "status"], ["mcp", "bitwarden-auth", "clear"], ["status"], ["doctor"],
                     ["schedule", "list"], ["schedule", "add", "--at", "22:35", "--title", "Check", "--", "x"],
                     ["schedule", "cancel", "step:1"], ["schedule"],
                     ["space", "publish", "{}"], ["space", "publish", "-"], ["space", "list", "--json"],
                     ["space", "history", "ABCDEF12"], ["spaces", "list"],
                     ["queue"], ["queue", "list"], ["queue", "list", "ABCDEF12"],
                     ["queue", "edit", "ABCDEF12", "12345678", "--text", "updated"],
                     ["queue", "merge", "ABCDEF12", "12345678", "87654321"],
                     ["queue", "reorder", "ABCDEF12", "--front", "87654321"],
                     ["queue", "remove", "ABCDEF12", "12345678"],
                     ["restart"], ["restart", "--when-idle"], ["restart", "--now"],
                     ["restart", "status", "--json"], ["restart", "cancel"],
                     ["sandbox"], ["sandbox", "status"], ["sandbox", "profile", "ABCDEF12"],
                     ["sandbox", "test"], ["sandbox", "test", "--mode", "workspace-write-offline"],
                     ["sandbox", "set", "ABCDEF12", "workspace-write"],
                     ["telemetry"], ["telemetry", "summary", "--days", "7", "--by", "model"],
                     ["telemetry", "summary", "--by", "hook", "--json"],
                     ["eval"], ["eval", "run"], ["eval", "run", "--suite", "policy", "--json"],
                     ["gates"], ["gates", "plan"], ["gates", "plan", "--tier", "ship", "--base", "main"],
                     ["gates", "run", "--tier", "inner"], ["gates", "trust"], ["gates", "compact"]]:
            self.assertTrue(self.routed(*args), args)

    def test_questions_stay_questions(self):
        for args in [["privacy", "settings", "for", "my", "tabs?"], ["muse", "about", "this"],
                     ["sim", "racing", "games?"], ["api", "design", "review"], ["handoffs", "from", "today?"],
                     ["tab", "completion", "in", "zsh?"], ["schedule", "a", "meeting", "for", "me"],
                     ["action", "movies", "tonight?"], ["trigger", "warning", "rules?"],
                     ["artifact", "in", "my", "shader?"], ["mascot", "ideas", "for", "an", "app?"],
                     ["space", "station", "tonight?"], ["spaces", "or", "tabs?"],
                     ["queue", "theory", "explained?"], ["restart", "my", "router?"],
                     ["sandbox", "games", "for", "switch?"],
                     ["telemetry", "basics", "for", "games?"],
                     ["eval", "expression", "in", "python?"],
                     ["gates", "of", "hell", "meaning?"],
                     ["why", "is", "the", "sky", "blue"], ["summarize", "privacy", "test"]]:
            self.assertFalse(self.routed(*args), args)
        self.assertFalse(self.routed())

    def test_runs_dispatch_preserves_journal_and_ledger(self):
        calls = []
        orig_host = self.cli.run_host_command
        orig_inspect = self.cli.inspect_runs
        orig_argv = sys.argv
        try:
            self.cli.run_host_command = lambda a: (calls.append(("host", a)) or 0)
            self.cli.inspect_runs = lambda ident=None: (calls.append(("inspect", ident)) or 0)
            for argv in [["cantrip", "runs"], ["cantrip", "runs", "8c1e3f7a"],
                         ["cantrip", "runs", "list"], ["cantrip", "runs", "compare", "a", "b"],
                         ["cantrip", "runs", "--json"]]:
                sys.argv = argv
                self.assertEqual(self.cli.main(), 0)
        finally:
            self.cli.run_host_command = orig_host
            self.cli.inspect_runs = orig_inspect
            sys.argv = orig_argv
        self.assertEqual(calls, [
            ("inspect", None),
            ("inspect", "8c1e3f7a"),
            ("host", ["runs", "list"]),
            ("host", ["runs", "compare", "a", "b"]),
            ("host", ["runs", "--json"]),
        ])


if __name__ == "__main__":
    unittest.main()
