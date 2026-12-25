"""Scripts/mail-refresh against a stand-in Mail: a small program this test builds, starts and pauses.

The real Mail is never asked, stopped or opened: the script gets the stand-in's path, and it only
kills a process whose executable is that path. MAIL_REFRESH_SCRIPT runs the tests on another copy of
the script (the gate's broken variants).
"""

import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = os.environ.get("MAIL_REFRESH_SCRIPT", str(ROOT / "Scripts/mail-refresh"))
MINUTE = 60

# The stand-in for the AppleEvent: a paused Mail times out, a running one accepts the request.
CHECK = r"""#!/bin/bash
echo asked >> "$FAKE/asked"
if [ -f "$FAKE/denied" ]; then
    echo "execution error: Not authorized to send Apple events to Mail. (-1743)" >&2; exit 1
fi
case "$(ps -o state= -p "$(cat "$FAKE/pid")")" in
    ""|T*|Z*) echo "execution error: Mail got an error: AppleEvent timed out. (-1712)" >&2; exit 1 ;;
esac
"""
# The stand-in for `open -g -a Mail`; with $FAKE/stays-frozen the new Mail doesn't answer either.
OPEN = r"""#!/bin/bash
echo opened >> "$FAKE/opened"
"$FAKE/Mail.app/Contents/MacOS/Mail" >/dev/null 2>&1 </dev/null &
echo $! > "$FAKE/pid"
# Until it has started, a pause would hit this shell's copy of itself instead.
until /usr/sbin/lsof -a -p $! -d txt -Fn 2>/dev/null | grep -q "/MacOS/Mail$"; do sleep 0.05; done
if [ -f "$FAKE/stays-frozen" ]; then kill -STOP $!; fi
"""


class MailRefreshTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.build = Path(tempfile.mkdtemp(prefix="mail-refresh-build-"))
        source = cls.build / "mail.c"
        source.write_text("#include <unistd.h>\nint main(void) { alarm(300); for (;;) pause(); }\n")
        subprocess.run(["/usr/bin/cc", str(source), "-o", str(cls.build / "Mail")], check=True)

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.build, ignore_errors=True)

    def setUp(self):
        self.fake = Path(tempfile.mkdtemp(prefix="mail-refresh-")).resolve()
        self.state = self.fake / "state"
        self.index = self.fake / "index"
        self.app = self.fake / "Mail.app"
        self.install(self.app)
        for name, text in (("check", CHECK), ("open", OPEN)):
            (self.fake / name).write_text(text)
            (self.fake / name).chmod(0o755)
        self.env = dict(
            os.environ, FAKE=str(self.fake), CANTRIP_MAIL_REFRESH_DIR=str(self.state),
            CANTRIP_MAIL_INDEX=str(self.index), CANTRIP_MAIL_APP=str(self.app),
            CANTRIP_MAIL_CHECK_COMMAND=f'"{self.fake}/check"', CANTRIP_MAIL_OPEN_COMMAND=f'"{self.fake}/open"',
            CANTRIP_MAIL_ANSWER_WAIT="3")
        self.env.pop("CANTRIP_MAIL_REFRESH_LOCKED", None)
        self.started = []
        self.set_index_age(120 * MINUTE)
        self.start_mail()

    def tearDown(self):
        for pid in self.started + [self.pid()]:
            if self.executable(pid).startswith(str(self.fake)):  # only what this test started
                os.kill(pid, signal.SIGKILL)
        shutil.rmtree(self.fake, ignore_errors=True)

    # --- the stand-in ---

    def install(self, app):
        (app / "Contents/MacOS").mkdir(parents=True)
        shutil.copy(self.build / "Mail", app / "Contents/MacOS/Mail")

    def start_mail(self):
        subprocess.run([str(self.fake / "open")], env=self.env, check=True)
        (self.fake / "opened").unlink()
        self.started.append(self.pid())

    def freeze(self):
        os.kill(self.pid(), signal.SIGSTOP)
        deadline = time.time() + 10
        while not self.state_of(self.pid()).startswith("T"):
            self.assertLess(time.time(), deadline, "the stand-in Mail did not pause")
            time.sleep(0.05)

    def set_index_age(self, seconds, wal=None):
        now = time.time()
        for path, age in ((self.index, seconds), (Path(f"{self.index}-wal"), seconds if wal is None else wal)):
            path.touch()
            os.utime(path, (now - age, now - age))

    def pid(self):
        return int((self.fake / "pid").read_text())

    @staticmethod
    def state_of(pid):
        return subprocess.run(["/bin/ps", "-o", "state=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()

    @staticmethod
    def executable(pid):
        out = subprocess.run(["/usr/sbin/lsof", "-a", "-p", str(pid), "-d", "txt", "-Fn"], capture_output=True, text=True)
        return next((line[1:] for line in out.stdout.splitlines() if line.startswith("n")), "")

    def alive(self, pid):
        return self.executable(pid) != ""

    def count(self, name):
        path = self.fake / name
        return len(path.read_text().splitlines()) if path.exists() else 0

    def command(self, *options):
        return [SCRIPT, "--settle-timeout", "1", *options]

    def refresh(self, *options, **env):
        return subprocess.run(self.command(*options), env=dict(self.env, **env), capture_output=True, text=True, timeout=90)

    def assert_left_alone(self, pid):
        self.assertTrue(self.alive(pid), "Mail was killed")
        self.assertEqual(self.count("opened"), 0, "Mail was opened again")

    # --- relaunching ---

    def test_a_frozen_mail_is_relaunched_once_and_the_refresh_succeeds(self):
        frozen = self.pid()
        self.freeze()
        result = self.refresh()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("after relaunching a frozen Mail", result.stdout)
        self.assertFalse(self.alive(frozen))
        self.assertTrue(self.alive(self.pid()))
        self.assertEqual(self.count("opened"), 1)
        log = (self.state / "relaunch.log").read_text()
        self.assertIn(f"index unchanged for 120m): relaunching it (pid {frozen})", log)
        self.assertIn("Mail answered", log)

    def test_a_second_freeze_within_the_hour_is_not_relaunched(self):
        self.freeze()
        self.assertEqual(self.refresh().returncode, 0)
        second = self.pid()
        self.freeze()
        result = self.refresh("--max-age", "0")
        self.assertEqual(result.returncode, 1)
        self.assertIn("already relaunched 0m ago (at most once an hour)", result.stderr)
        self.assertTrue(self.alive(second))
        self.assertEqual(self.count("opened"), 1)
        # An hour later it may be relaunched again.
        os.utime(self.state / "last-relaunch", (time.time() - 61 * MINUTE,) * 2)
        self.assertEqual(self.refresh("--max-age", "0").returncode, 0)
        self.assertEqual(self.count("opened"), 2)

    def test_jobs_at_the_same_time_share_one_relaunch(self):
        self.freeze()
        jobs = [subprocess.Popen(self.command(), env=self.env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
                for _ in range(3)]
        outputs = [job.communicate(timeout=90)[0] for job in jobs]
        self.assertEqual([job.returncode for job in jobs], [0, 0, 0])
        self.assertEqual(self.count("opened"), 1)
        self.assertEqual(sum("using that refresh" in out for out in outputs), 2, outputs)

    def test_mail_still_dead_after_a_relaunch_is_a_clear_error(self):
        self.freeze()
        (self.fake / "stays-frozen").touch()
        result = self.refresh()
        self.assertEqual(result.returncode, 1)
        self.assertRegex(result.stderr, r"Mail is still not answering \d+s after a relaunch")
        self.assertIn("still not answering", (self.state / "relaunch.log").read_text())
        self.assertFalse((self.state / "last-refresh").exists(), "a failed refresh must not be shared")
        self.assertEqual(self.refresh().returncode, 1)
        self.assertEqual(self.count("opened"), 1)

    # --- leaving Mail alone ---

    def test_a_quiet_mail_that_answers_is_left_alone(self):
        self.set_index_age(24 * 60 * MINUTE)
        pid = self.pid()
        result = self.refresh()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("relaunch", result.stdout + result.stderr)
        self.assert_left_alone(pid)
        self.assertFalse((self.state / "relaunch.log").exists())

    def test_a_mail_that_wrote_its_index_within_45_minutes_is_left_alone(self):
        self.freeze()
        self.set_index_age(120 * MINUTE, wal=44 * MINUTE)
        result = self.refresh()
        self.assertEqual(result.returncode, 1)
        self.assertIn("Not relaunching it: its index changed 44m ago", result.stderr)
        self.assert_left_alone(self.pid())

    def test_an_index_that_cannot_be_read_never_counts_as_frozen(self):
        self.freeze()
        result = self.refresh(CANTRIP_MAIL_INDEX=str(self.fake / "missing"))
        self.assertEqual(result.returncode, 1)
        self.assertIn("its index can't be read", result.stderr)
        self.assert_left_alone(self.pid())

    def test_missing_automation_permission_never_relaunches(self):
        (self.fake / "denied").touch()
        result = self.refresh()
        self.assertEqual(result.returncode, 1)
        self.assertIn("(-1743)", result.stderr)
        self.assertIn("did not accept the refresh request", result.stderr)
        self.assert_left_alone(self.pid())

    def test_another_program_named_mail_is_never_killed(self):
        other = self.fake / "Other.app"
        self.install(other)
        process = subprocess.Popen([str(other / "Contents/MacOS/Mail")])
        try:
            self.freeze()
            self.assertEqual(self.refresh().returncode, 0)
            self.assertIsNone(process.poll(), "a program that only shares Mail's name was killed")
        finally:
            process.kill()
            process.wait()

    def test_a_stand_in_request_never_relaunches_the_real_mail(self):
        self.freeze()
        env = {k: v for k, v in self.env.items() if k != "CANTRIP_MAIL_APP"}
        result = subprocess.run(self.command(), env=env, capture_output=True, text=True, timeout=90)
        self.assertEqual(result.returncode, 1)
        self.assertIn("check command failed", result.stderr)
        self.assertFalse((self.state / "last-relaunch").exists())
        self.assert_left_alone(self.pid())


def run_side_by_side(names):
    """Each test in a process of its own, four at a time: they mostly wait. Returns the failures' output."""
    def run(name):
        done = subprocess.run([sys.executable, __file__, f"MailRefreshTests.{name}"], capture_output=True, text=True)
        print(f"{name} ... {'ok' if done.returncode == 0 else 'FAIL'}", flush=True)
        return "" if done.returncode == 0 else done.stderr

    with ThreadPoolExecutor(4) as pool:
        return [output for output in pool.map(run, names) if output]


if __name__ == "__main__":
    if len(sys.argv) > 1:
        unittest.main()
    tests = unittest.TestLoader().getTestCaseNames(MailRefreshTests)
    failures = run_side_by_side(tests)
    print("\n".join(failures) + f"\nRan {len(tests)} tests: " + (f"{len(failures)} failed" if failures else "OK"))
    sys.exit(1 if failures else 0)
