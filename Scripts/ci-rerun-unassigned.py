#!/usr/bin/env python3
"""Re-runs the jobs of Cantrip CI on main that never got a GitHub-hosted runner, and no others.

When GitHub has no free hosted Mac it cancels a job after 15 minutes ("The job was not acquired by
Runner of type hosted even after multiple attempts") and the run shows red although nothing was
tested. .github/workflows/ci-rerun-unassigned.yml runs this script with --apply when a CI run ends
and twice an hour. A job that started keeps its result, whatever that is.

    Scripts/ci-rerun-unassigned.py                     what it would do now (changes nothing)
    Scripts/ci-rerun-unassigned.py --run ID [--attempt N]   which jobs of that run it selects (changes nothing)

It needs `gh`, signed in or with GH_TOKEN set.
"""

from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
from dataclasses import dataclass, field
from datetime import datetime, timedelta, timezone
from typing import Dict, List, Optional

REPO = "FlyingViet/cantrip"
WORKFLOW = "ci.yml"
BRANCH = "main"
# Events whose runs test main's own commits and share main's concurrency group.
MAIN_EVENTS = ("push", "workflow_dispatch")
NOT_ACQUIRED = "The job was not acquired by Runner of type hosted"

# Minutes to wait after attempt 1, 2, 3 and 4. There is no entry for attempt 5, so a run gets at
# most 4 automatic re-runs. Re-runs started by a person count too.
WAIT_MINUTES = (0, 15, 30, 60)
MAX_ATTEMPTS = len(WAIT_MINUTES) + 1

GOOD = ("success", "skipped", "neutral")


def never_got_runner(job: dict, annotations: List[dict]) -> bool:
    """Every sign has to agree: no runner, no step, cancelled, and GitHub's own words for why.
    The conclusion alone also covers a person's cancel and a newer push."""
    return (
        job.get("status") == "completed"
        and job.get("conclusion") == "cancelled"
        and not job.get("runner_id")
        and not job.get("runner_name")
        and not job.get("steps")
        and "self-hosted" not in [str(label).lower() for label in job.get("labels") or []]
        and any(a.get("annotation_level") == "failure" and str(a.get("message") or "").startswith(NOT_ACQUIRED)
                for a in annotations)
    )


@dataclass
class Plan:
    action: str  # "none", "wait", "rerun-failed-jobs" or "rerun-job"
    reason: str
    jobs: List[dict] = field(default_factory=list)


def parse_time(text: str) -> datetime:
    return datetime.fromisoformat(text.replace("Z", "+00:00"))


def selected(jobs: List[dict], annotations: Dict[str, List[dict]]) -> List[dict]:
    return [job for job in jobs if never_got_runner(job, annotations.get(str(job["id"])) or [])]


def plan(run: dict, jobs: List[dict], annotations: Dict[str, List[dict]], now: datetime) -> Plan:
    """What to do about main's newest CI run, once no CI run on main is active."""
    if run["status"] != "completed":
        return Plan("wait", "the run hasn't finished")
    if run["conclusion"] != "failure":
        return Plan("none", f"the run ended as {run['conclusion']}")
    unassigned = selected(jobs, annotations)
    if not unassigned:
        return Plan("none", "every job that isn't green got a runner, so its result stands")
    attempt = run["run_attempt"]
    if attempt >= MAX_ATTEMPTS:
        return Plan("none", f"attempt {attempt} reached the limit of {MAX_ATTEMPTS}; the run stays red")
    due = parse_time(run["updated_at"]) + timedelta(minutes=WAIT_MINUTES[attempt - 1])
    if now < due:
        return Plan("wait", f"attempt {attempt + 1} is due at {due:%H:%M} UTC", unassigned)
    not_green = [job for job in jobs if job.get("conclusion") not in GOOD]
    # rerun-failed-jobs also repeats jobs that really failed, so it's used only when there are none.
    # Otherwise one job at a time: GitHub refuses a second one while the first runs, and the next
    # pass picks it up.
    if len(unassigned) == len(not_green):
        return Plan("rerun-failed-jobs", "no job of this run that got a runner failed", unassigned)
    return Plan("rerun-job", "another job of this run really failed and keeps its result", unassigned[:1])


def latest_results(jobs: List[dict], attempt: int) -> List[dict]:
    """Each job's last result up to `attempt`. Read from every attempt, so a job that really failed
    still counts after a re-run of another job."""
    latest: Dict[str, dict] = {}
    for job in sorted(jobs, key=lambda j: (j["run_attempt"], j["id"])):
        if job["run_attempt"] <= attempt:
            latest[job["name"]] = job
    return list(latest.values())


def newest_main_run(runs: List[dict], repo: str = REPO):
    """(newest run on main, active runs on main). A pull request's run can come from a branch that
    is also called main, so the event and the repository count, not only the branch name."""
    ours = [r for r in runs if r["event"] in MAIN_EVENTS and r["head_branch"] == BRANCH
            and (r.get("head_repository") or {}).get("full_name") == repo]
    newest = max(ours, key=lambda r: (r["created_at"], r["id"]), default=None)
    return newest, [r for r in ours if r["status"] != "completed"]


def api(path: str, method: str = "GET"):
    result = subprocess.run(["gh", "api", "-X", method, path], capture_output=True, text=True, timeout=60)
    if result.returncode != 0:
        raise RuntimeError(f"{method} {path}: {result.stderr.strip() or result.stdout.strip()}")
    return json.loads(result.stdout) if result.stdout.strip() else None


def load(base: str, run_id: int, attempt: Optional[int] = None):
    run = api(f"{base}/runs/{run_id}" + (f"/attempts/{attempt}" if attempt else ""))
    jobs = latest_results(api(f"{base}/runs/{run_id}/jobs?filter=all&per_page=100")["jobs"], run["run_attempt"])
    # Only a job that could be selected needs its annotations read.
    annotations = {str(job["id"]): api(f"{base.removesuffix('/actions')}/check-runs/{job['id']}/annotations")
                   for job in jobs if job.get("conclusion") == "cancelled"}
    return run, jobs, annotations


def describe(run: dict, jobs: List[dict], annotations: Dict[str, List[dict]]) -> List[str]:
    chosen = {job["id"] for job in selected(jobs, annotations)}
    lines = [f"run {run['id']} attempt {run['run_attempt']}: {run['status']}, {run['conclusion']}"]
    for job in sorted(jobs, key=lambda j: j["name"]):
        mark = "SELECTED    " if job["id"] in chosen else "not selected"
        lines.append(f"  {mark}  {job['name']} (job {job['id']}): {job['conclusion']}, "
                     f"runner {job.get('runner_name') or 'none'}, {len(job.get('steps') or [])} steps")
    return lines


def say(lines: List[str]) -> None:
    print("\n".join(lines))
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary:
        with open(summary, "a", encoding="utf-8") as handle:
            handle.write("```\n" + "\n".join(lines) + "\n```\n")


def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--repo", default=REPO)
    parser.add_argument("--run", type=int, help="only show what is selected in this run")
    parser.add_argument("--attempt", type=int, help="with --run: this attempt instead of the last one")
    parser.add_argument("--apply", action="store_true", help="start the re-run")
    args = parser.parse_args(argv)
    if args.apply and args.run:
        parser.error("--run only shows a selection; it can't be combined with --apply")
    base = f"repos/{args.repo}/actions"

    if args.run:
        say(describe(*load(base, args.run, args.attempt)))
        return 0

    # One list per event: runs of pull requests from a branch called main can't push ours off the page.
    runs = [run for event in MAIN_EVENTS for run in
            api(f"{base}/workflows/{WORKFLOW}/runs?branch={BRANCH}&event={event}&per_page=50")["workflow_runs"]]
    newest, active = newest_main_run(runs, args.repo)
    if newest is None:
        say(["no CI run on main"])
        return 0
    if active:
        # A run that waits for main's concurrency group is cancelled when another one joins it, so
        # nothing is re-run until the group is empty.
        say([f"nothing re-run: CI run {active[0]['id']} on main is {active[0]['status']}"])
        return 0
    run, jobs, annotations = load(base, newest["id"])
    decision = plan(run, jobs, annotations, datetime.now(timezone.utc))
    lines = describe(run, jobs, annotations) + [f"{decision.action}: {decision.reason}"]
    if not decision.action.startswith("rerun"):
        say(lines)
        return 0
    if not args.apply:
        say(lines + ["not started: --apply is missing"])
        return 0
    path = (f"{base}/runs/{run['id']}/rerun-failed-jobs" if decision.action == "rerun-failed-jobs"
            else f"{base}/jobs/{decision.jobs[0]['id']}/rerun")
    try:
        api(path, "POST")
    except RuntimeError as error:
        current = api(f"{base}/runs/{run['id']}")
        if current["run_attempt"] == run["run_attempt"] and current["status"] == "completed":
            say(lines + [f"GitHub refused the re-run: {error}"])
            return 1
        say(lines + ["someone else re-ran it first"])
        return 0
    say(lines + [f"started attempt {run['run_attempt'] + 1} of at most {MAX_ATTEMPTS}: "
                 + ", ".join(job["name"] for job in decision.jobs)])
    return 0


if __name__ == "__main__":
    sys.exit(main())
