"""Scripts/with-temp-home leaves no folder behind after success, failure, an interruption or a kill.

Each case runs a real `make` recipe whose test writes into its home from a process of its own, as `swift
test` does. The same cases run with the recipe the Makefile had until 2026-12-28 (`mktemp -d` and an EXIT
trap), which must leave folders behind: the negative control.
"""

import os
import re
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
WRAPPER = ROOT / "Scripts/with-temp-home"

# Writes into its home for up to 30 s, again and again, whatever happens to its parent.
WRITER = """import os, sys, time
home, notes, seconds, code = sys.argv[1], sys.argv[2], float(sys.argv[3]), int(sys.argv[4])
if os.fork() == 0:
    open(notes + "/writer.part", "w").write(str(os.getpid())); os.rename(notes + "/writer.part", notes + "/writer")
    end = time.time() + 30
    while time.time() < end and not os.path.exists(notes + "/enough"):
        os.makedirs(home + "/Library/Caches", exist_ok=True); time.sleep(0.02)
    os._exit(0)
while not os.path.exists(notes + "/writer") or not os.path.isdir(home + "/Library/Caches"): time.sleep(0.01)
open(notes + "/test", "w").write(f"{os.getpid()} {os.getppid()}")
open(notes + "/home.part", "w").write(home); os.rename(notes + "/home.part", notes + "/home")
end = time.time() + seconds
while time.time() < end and not os.path.exists(notes + "/finish"): time.sleep(0.02)
sys.exit(code)
"""
NEW = """run: SHELL = {wrapper}
run:
\t@H="$$TEST_HOME"; {python} {writer} "$$H" {notes} {seconds} {code}
"""
OLD = """run:
\t@H="$$(mktemp -d)"; trap 'rm -rf "$$H"' EXIT; {python} {writer} "$$H" {notes} {seconds} {code}
"""
# name: how long the test runs at most, its exit status, the signal sent and whether only `make` gets it
CASES = {
    "success": (0, 0, None, False),
    "failure": (0, 3, None, False),
    "Ctrl-C": (60, 0, signal.SIGINT, False),
    "hang-up": (60, 0, signal.SIGHUP, False),
    "terminated": (60, 0, signal.SIGTERM, False),
    "only make terminated": (60, 0, signal.SIGTERM, True),
    "killed": (60, 0, signal.SIGKILL, False),
}


def alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False


def until(condition, seconds: float) -> bool:
    """`seconds` only ends a test that hangs."""
    end = time.time() + seconds
    while time.time() < end:
        if condition():
            return True
        time.sleep(0.02)
    return condition()


def left_behind(recipe: str, case: str) -> bool:
    """Whether the test's home exists once everything the recipe started is gone."""
    seconds, code, number, only_make = CASES[case]
    with tempfile.TemporaryDirectory(prefix="with-temp-home-test-") as notes:
        writer = Path(notes) / "writer.py"
        writer.write_text(WRITER)
        makefile = Path(notes) / "Makefile"
        makefile.write_text(recipe.format(wrapper=WRAPPER, python=sys.executable, writer=writer, notes=notes,
                                          seconds=seconds, code=code))
        make = subprocess.Popen(["make", "-f", str(makefile), "run"], start_new_session=True,
                                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        if not until((Path(notes) / "home").exists, 60):
            raise AssertionError(f"{case}: the test never started")
        home, pid = Path((Path(notes) / "home").read_text()), int((Path(notes) / "writer").read_text())
        try:
            if number is not None:
                (os.kill if only_make else os.killpg)(make.pid, number)
            status = make.wait(60)
            assert (status == 0) == (case == "success"), f"{case}: make said {status}"
            if recipe == NEW:
                assert until(lambda: not alive(pid) and not home.exists(), 30) or home.exists(), f"{case}: a process is left"
            else:
                # The shell removes the home when the test ends; one that outlived it writes again.
                (Path(notes) / "finish").touch()
                test = [int(pid) for pid in (Path(notes) / "test").read_text().split()]
                assert until(lambda: not any(map(alive, test)), 30), f"{case}: the test didn't end"
                until(home.exists, 0.5)
                (Path(notes) / "enough").touch()
                until(lambda: not alive(pid), 30)
            return home.exists()
        finally:
            (Path(notes) / "enough").touch()
            until(lambda: not alive(pid), 30)
            assert re.search(r"/(tmp\.\w+|cantrip-verify-home-\w+)$", str(home)), home
            shutil.rmtree(home, ignore_errors=True)


def outcome(recipe: str) -> dict:
    with ThreadPoolExecutor(len(CASES)) as pool:
        return dict(zip(CASES, pool.map(lambda case: left_behind(recipe, case), CASES)))


class WithTempHomeTests(unittest.TestCase):
    def test_nothing_is_left_on_any_way_out(self):
        left = outcome(NEW)
        print("with-temp-home: " + ", ".join(f"{case} {'LEFT' if there else 'removed'}" for case, there in left.items()))
        self.assertEqual([case for case, there in left.items() if there], [])

    def test_control_the_old_recipe_leaves_folders(self):
        left = outcome(OLD)
        print("mktemp and a trap: " + ", ".join(f"{case} {'LEFT' if there else 'removed'}" for case, there in left.items()))
        self.assertTrue(left["killed"] and left["only make terminated"], left)

    def run_wrapper(self, *arguments, **options):
        return subprocess.run([str(WRAPPER), *arguments], capture_output=True, text=True, timeout=60, **options)

    def test_a_command_gets_the_home_and_its_status_and_input_pass_through(self):
        done = self.run_wrapper("sh", "-c", 'cat; echo "$HOME|$CFFIXED_USER_HOME|$TEST_HOME"; ls -A "$HOME"; exit 7', input="in\n")
        said, homes = done.stdout.splitlines()
        self.assertEqual((said, done.returncode), ("in", 7))
        self.assertEqual(len(set(homes.split("|"))), 1)
        self.assertFalse(os.path.exists(homes.split("|")[0]))

    def test_a_recipe_keeps_the_real_home(self):
        done = self.run_wrapper("-c", 'echo "$HOME"; test -d "$TEST_HOME"')
        self.assertEqual((done.stdout.strip(), done.returncode), (os.environ["HOME"], 0))

    def test_folders_nobody_may_write_to_go_too(self):
        done = self.run_wrapper("-c", 'echo "$TEST_HOME"; mkdir -p "$TEST_HOME/a/b"; touch "$TEST_HOME/a/b/c"; chmod -R a-w "$TEST_HOME"')
        self.assertEqual(done.returncode, 0)
        self.assertFalse(os.path.exists(done.stdout.strip()))

    def test_a_command_that_cannot_start_leaves_nothing(self):
        with tempfile.TemporaryDirectory() as folder:
            done = self.run_wrapper("/nonexistent/tool", env=dict(os.environ, TMPDIR=folder))
            self.assertEqual((done.returncode, os.listdir(folder)), (127, []))

    def test_a_process_that_left_the_group_is_stopped_too(self):
        # As `swift test` starts xctest: in a session of its own, here with a test that hangs.
        with tempfile.TemporaryDirectory() as folder:
            note = Path(folder) / "note"
            child = "import os,sys,time; os.setsid(); open(sys.argv[1]+'.part','w').write(f\"{os.getpid()} {os.environ['HOME']}\"); " \
                    "os.rename(sys.argv[1]+'.part', sys.argv[1]); time.sleep(60)"
            started = subprocess.Popen([str(WRAPPER), "sh", "-c", '"$0" -c "$1" "$2" & wait', sys.executable, child, str(note)])
            self.assertTrue(until(note.exists, 60))
            pid, home = note.read_text().split()
            started.kill()
            started.wait()
            self.assertTrue(until(lambda: not alive(int(pid)) and not os.path.exists(home), 30))

    def test_killed_alone_it_still_ends_its_command(self):
        with tempfile.TemporaryDirectory() as folder:
            note = Path(folder) / "note"
            started = subprocess.Popen([str(WRAPPER), "sh", "-c", f'echo "$$ $HOME" > {note}.part; mv {note}.part {note}; sleep 60'])
            self.assertTrue(until(note.exists, 60))
            pid, home = note.read_text().split()
            started.kill()
            started.wait()
            self.assertTrue(until(lambda: not alive(int(pid)) and not os.path.exists(home), 30))


if __name__ == "__main__":
    unittest.main(verbosity=0)  # make runs suites side by side: progress dots would run into their lines
