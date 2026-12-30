"""Client suites the gate requires but doesn't run: iPhone, Familiar, the Mac Home window, Windows.

They need a simulator, a Release archive or minutes of building, so each runs once per version of
its sources and leaves a result: a `Scripts/cantrip-verify` report or a GitHub Actions run, reduced
to one line of Verification/client-results.jsonl and keyed by a hash of what the suite compiles and
reads. No result for the current sources, a failed one, or one in which a named test class didn't
run fails the gate. See "How client suite results enter the stamp" in Verification/README.md.
"""

from __future__ import annotations

import hashlib
import importlib.machinery
import importlib.util
import json
import os
import posixpath
import re
import subprocess
import sys
import tempfile
from dataclasses import dataclass
from pathlib import Path
from typing import Callable, Dict, List, Optional, Tuple

from . import SCHEMA, fingerprint, store
from .model import Control, Result

TIER = "RECORDED SUITE"
RESULTS = "Verification/client-results.jsonl"
FEATURE_MAP = "docs/feature-map.json"
KEEP_PER_SUITE = 3
WINDOWS = "Clients/CantripGatewayMac/windows/"
SHARED_APPLE = ("Clients/CantripIOS/Sources/", "Clients/CantripIOS/Shared/", "Sources/Cantrip/ReplyCheckpoints.swift")
FAMILIAR_APP = SHARED_APPLE + ("Clients/CantripFamiliar/Sources/", "Clients/CantripFamiliar/project.yml",
                               "Sources/Cantrip/FamiliarBotWire.swift")


@dataclass(frozen=True)
class ClientSuite:
    name: str
    feature: str  # its id in docs/feature-map.json, run by Scripts/cantrip-verify
    inputs: Tuple[str, ...]  # path prefixes and files: everything it compiles or reads
    project: str = ""  # XcodeGen project whose sources `inputs` must cover
    unused_targets: Tuple[str, ...] = ()  # targets of that project this suite doesn't build
    workflow: str = ""  # the GitHub Actions workflow that runs the same suite, if any


SUITES = [
    ClientSuite("ios-tests", "ios-client-gate",
                SHARED_APPLE + ("Clients/CantripIOS/Tests/", "Clients/CantripIOS/Widgets/", "Clients/CantripIOS/Watch/",
                                "Clients/CantripIOS/project.yml", "Specs/turn-events/", "Tests/Fixtures/cluster/"),
                "Clients/CantripIOS/project.yml", ("HermesUITests", "CantripWatchTests")),
    ClientSuite("familiar-tests", "familiar-suite", FAMILIAR_APP + ("Clients/CantripFamiliar/Tests/",),
                "Clients/CantripFamiliar/project.yml", ("CantripFamiliarUITests",)),
    ClientSuite("familiar-stack-audit", "familiar-stack-audit",
                FAMILIAR_APP + ("Scripts/familiar-stack-audit.py", "Scripts/ios-release-launch-check.py"),
                "Clients/CantripFamiliar/project.yml", ("CantripFamiliarTests", "CantripFamiliarUITests")),
    ClientSuite("mac-home-tests", "macos-gateway-home",
                SHARED_APPLE + ("Clients/CantripIOS/Tests/", "Clients/CantripGatewayMac/Sources/",
                                "Clients/CantripGatewayMac/Embedded/", "Clients/CantripGatewayMac/Resources/",
                                "Clients/CantripGatewayMac/Tests/", "Clients/CantripGatewayMac/project.yml",
                                "Clients/CantripGatewayMac/Makefile", "Tests/Fixtures/cluster/"),
                "Clients/CantripGatewayMac/project.yml"),
    ClientSuite("windows-tests", "windows-unified-host-client",
                (WINDOWS, "Specs/turn-events/", "Tests/Fixtures/cluster/", "Clients/CantripIOS/project.yml",
                 "Sources/Cantrip/RemoteControl/RemoteWebApp.swift"),
                workflow="Gateway Windows app"),
]
BY_NAME = {s.name: s for s in SUITES}


@dataclass(frozen=True)
class Requirement:
    """One ledger obligation: the classes (or `Class/test`) each suite's result must show passing."""
    id: str
    what: str
    needs: Dict[str, Tuple[str, ...]]


def _vitest(*names: str) -> Tuple[str, ...]:
    return tuple(f"tests/{n}.test.ts" for n in names)


REQUIREMENTS = [
    Requirement("recorded-reply-checkpoint-rows", "the iPhone and Windows splitters give the shared recorded rows",
                {"ios-tests": ("CantripReplyCheckpointsTests", "CantripWorkNotesTests"),
                 "windows-tests": _vitest("reply-checkpoints", "work-notes")}),
    Requirement("recorded-tab-checks-running", "every client groups a tab whose checks run under Active",
                {"ios-tests": ("CantripTabChecksStateTests",), "mac-home-tests": ("CantripTabChecksStateTests",),
                 "windows-tests": _vitest("sections", "host-checks-running")}),
    Requirement("recorded-transcript-row-layout", "real recycled transcript cells fit their new row on the first pass",
                {"ios-tests": (
                    "CantripCollectionTranscriptTests/testRecycledCellFitsCompletedAnswerAndThreadQuoteOnFirstPass",
                    "CantripCollectionTranscriptTests/testReturningToChangedReplyDoesNotReuseOldHeightAboveStatusCard")}),
    Requirement("recorded-prompt-client-refresh", "the real client shows a question on the open tab from the event stream",
                {"ios-tests": ("CantripSSETests/testPromptOnOpenTabShowsFromSSEWithoutSwitchingTabs",)}),
    Requirement("recorded-streaming-reply-behaviour",
                "a streamed reply keeps the reader's place, resumes after the last event, ends as its final text and card, and never opens the reasoning",
                {"ios-tests": (
                    "CantripSSETests/testDroppedStreamResumesAfterTheLastEventAndShowsTheFinishedAnswerAndCard",
                    "CantripSSETests/testTheStatusLineShowsWhatTheStreamReportsUntilTheTurnEnds",
                    "CantripSSETests/testStreamingProtocolAndCardFencesHiddenMidStreamAndReconciledAcrossQueuedTurn",
                    "CantripSSETests/testLongLiveProgressReconcilesWithoutTextOrLosingTheActiveRow",
                    "ChatTranscriptLayoutTests/testOpensAtActualEndOfVariableHeightTranscript",
                    "CantripReasoningTests/testLiveProgressNeverOpensTheClosedReasoningSection",
                    "CantripHomeTests/testHomeHandoffCardsDecodeAndOpenTheirTab",
                    "CantripCollectionTranscriptTests/testStreamingMarkdownPast512BytesAppendsDownwardWithoutPushUpOrBounceWhileDraggingAndParked",
                    "CantripCollectionTranscriptTests/testEarlyUpwardPrefetchTriggersWithinThreeViewportsAndChainsWithoutOverlap",
                    "CantripCollectionTranscriptTests/testPrependDuringActiveDragKeepsReadingAnchorAndPanTrackingIntact",
                    "CantripCollectionTranscriptTests/testZeroJumpSynchronousPrependPreservesVisualAnchorUnderHeaderInset",
                    "CantripCollectionTranscriptTests/testScrollUpSlightlyThenBackDownWithRubberBandHidesLatestAndResumesFollow",
                    "CantripCollectionTranscriptTests/testTabEntryImmediateUpwardScrollThroughColdVariableHeightCellsNeverSnapsBackToBottom",
                    "CantripCollectionTranscriptTests/testTabEntryCachedToLiveGeneralReloadDuringActiveUpwardDragPreservesAnchorAndNeverSnapsToBottom",
                    "CantripCollectionTranscriptTests/testTurnViewSuppressesInlineThinkingMascotByDefaultAndAllowsStandaloneDirectLocal")}),
    Requirement("recorded-stream-append-views", "real text views fed a growing reply match one given it whole",
                {"ios-tests": ("CantripStreamAppendTests",), "mac-home-tests": ("CantripStreamAppendTests",)}),
    Requirement("recorded-small-redraw-and-launch-costs",
                "the sweep pauses, thumbnails are bounded, the window sets nothing unchanged, saved tabs decode off the main thread",
                {"ios-tests": ("CantripCardTests", "CantripArtifactThumbnailTests", "CantripSavedTabsTests"),
                 "mac-home-tests": ("CantripCardTests", "MacHomeWindowChromeTests", "CantripSavedTabsTests")}),
    Requirement("recorded-tab-list-poll", "an unchanged tab list poll answers 304 and announces nothing",
                {"ios-tests": ("CantripListPollingTests",), "mac-home-tests": ("CantripListPollingTests",)}),
    Requirement("recorded-client-redraws", "typing, back swipes and unchanged values don't rebuild transcript or rows",
                {"ios-tests": ("CantripPublishedValueTests", "ChatTranscriptCachesTests", "CantripTabRowContentTests"),
                 "mac-home-tests": ("CantripPublishedValueTests", "ChatTranscriptCachesTests", "CantripTabRowContentTests",
                                    "MacTranscriptIslandTests", "MacBackSwipeHolderTests")}),
    Requirement("recorded-windows-turn-contract", "the Windows host replays the shared turn fixtures and checkpoints scripted turns",
                {"windows-tests": _vitest("checkpoint-contract", "checkpoint-host")}),
    Requirement("recorded-windows-hook-tests", "the Windows hook engine and helper tests",
                {"windows-tests": _vitest("host-policy-hooks", "hooks-bridge")}),
    Requirement("recorded-cluster-clients", "the Windows host's cluster suites and the Apple clients' approvals",
                {"ios-tests": ("ClusterApprovalTests",), "mac-home-tests": ("ClusterApprovalTests",),
                 "windows-tests": _vitest("cluster-kernel", "cluster-secrets", "cluster-member", "cluster-fixtures",
                                          "cluster-devices-page", "cluster-settings", "cluster-client", "cluster-pake",
                                          "cluster-adoption", "cluster-phone-anywhere", "cluster-home-copy", "mdns",
                                          "single-device-settings-parity")}),
    Requirement("recorded-paste-sign-in-clients",
                "the clients ask for a pasted-code sign-in, show its link and field, send the code once and offer Terminal",
                {"ios-tests": ("CantripBackendsTests",), "mac-home-tests": ("CantripBackendsTests",),
                 "windows-tests": _vitest("backends")}),
    Requirement("recorded-agent-windows",
                "the clients list background windows, ask only for the pictures on screen, and never bring a stopped window back",
                {"ios-tests": ("CantripAgentWindowsTests",), "mac-home-tests": ("CantripAgentWindowsTests",),
                 "windows-tests": _vitest("agent-windows")}),
    Requirement("recorded-waiting-prompts-in-live",
                "the real clients list a question, a permission ask and a child action in Live, drop each once answered, and answer as the chat does",
                {suite: tuple(f"CantripApprovalsTests/{test}" for test in (
                    "testAQuestionAPermissionAskAndAChildActionShowInLiveAndAreGoneAfterTheAnswer",
                    "testAnAnswerInLiveIsTheOneTheChatSends",
                    "testAListedPromptIsCountedOnceAndNeedsNoRowThatOnlyOpensItsTab"))
                 for suite in ("ios-tests", "mac-home-tests")} | {"windows-tests": _vitest("waiting-prompts")}),
    Requirement("recorded-reply-voice",
                "Phonon speaks a reply in order and to its end, hands what it can't say to the system voice, and is used only when chosen and intact",
                {"ios-tests": ("PhononVoiceTests",), "mac-home-tests": ("PhononVoiceTests",)}),
    Requirement("recorded-familiar-reply-voice", "Familiar never offers, downloads or uses Phonon, even when it is saved as the engine",
                {"familiar-tests": ("FamiliarReplyVoiceTests",)}),
    Requirement("recorded-familiar-chat-opens", "Familiar's chat opens on screen after a swipe away",
                {"familiar-tests": ("FamiliarChatOpensTests",)}),
    Requirement("recorded-familiar-mascot", "Familiar's mascot moves with the voice and holds still with Reduce Motion",
                {"familiar-tests": ("FamiliarVoiceMascotTests",)}),
    Requirement("recorded-familiar-places-map", "a real map frames its pins after its size changes",
                {"familiar-tests": ("FamiliarVoiceDisplayTests/testAPlacesMapFramesItsPinsAfterItsSizeChanges",)}),
    Requirement("recorded-familiar-companion", "approval outcomes, redaction, dashboard tiles and the Home status line",
                {"familiar-tests": ("FamiliarCompanionTests",)}),
    Requirement("recorded-familiar-week-ahead", "Coming up keeps only one-off tasks, and the week places its reminders and calendar events on each day they cover",
                {"familiar-tests": ("FamiliarWeekAheadTests",)}),
    Requirement("recorded-familiar-root-stack", "no Familiar view body in a Release archive has an oversized stack frame",
                {"familiar-stack-audit": ("release-stack-audit", "release-stack-audit-control")}),
]


# --- what a result is keyed by ----------------------------------------------------------------

def _command_of(suite: ClientSuite, root: Path) -> str:
    """What the feature map runs for this suite: a pass of a shorter list of tests isn't this one's."""
    try:
        features = json.loads((root / FEATURE_MAP).read_text())["features"]
        return json.dumps(next(f["spec"] for f in features if f.get("id") == suite.feature), sort_keys=True)
    except (OSError, ValueError, KeyError, StopIteration):
        return ""


def inputs_sha(suite: ClientSuite, root: Path, manifest: Dict[str, str]) -> str:
    files = fingerprint.digest_of(manifest, suite.inputs)
    return hashlib.sha256(f"{files}\n{_command_of(suite, root)}".encode()).hexdigest()


def required_tests(suite_name: str) -> List[str]:
    return sorted({n for r in REQUIREMENTS for n in r.needs.get(suite_name, ()) if _is_test(n)})


def _is_test(name: str) -> bool:
    return "/" in name and not name.startswith("tests/")


# --- the results ------------------------------------------------------------------------------

def _local_path(suite: str, sha: str) -> Path:
    return store.cache_root() / "clients" / f"{suite}-{sha}.json"


def committed_results(root: Path) -> List[dict]:
    out = []
    try:
        lines = (root / RESULTS).read_text().splitlines()
    except OSError:
        return out
    for line in lines:
        try:
            row = json.loads(line)
        except ValueError:
            continue  # a merge marker or a damaged line is no result, so the gate asks for one
        if isinstance(row, dict) and row.get("schema") == SCHEMA:
            out.append(row)
    return out


def results_for(suite: ClientSuite, root: Path, sha: str) -> List[dict]:
    """Every result known for the suite, oldest first: the repository's and this Mac's for `sha`."""
    rows = [r for r in committed_results(root) if r.get("suite") == suite.name]
    local = store._read(_local_path(suite.name, sha))
    if local and local.get("schema") == SCHEMA and local.get("suite") == suite.name:
        rows.append(local)
    return sorted(rows, key=lambda r: str(r.get("recorded_at")))


def problem(suite_name: str, names: Tuple[str, ...], rows: List[dict], sha: str) -> Optional[str]:
    """Why these results don't show `names` passing for the inputs `sha`; None when they do."""
    exact = [r for r in rows if r.get("inputs") == sha]
    if not exact:
        if not rows:
            return f"{suite_name}: MISSING, no result is recorded"
        last = rows[-1]
        return (f"{suite_name}: STALE, no result for these sources (inputs {sha[:12]}); the newest, from "
                f"{last.get('recorded_at', '?')}, is for inputs {str(last.get('inputs'))[:12]}")
    newest = exact[-1]
    if newest.get("passed") is not True:
        return f"{suite_name}: FAILED for these sources at {newest.get('recorded_at', '?')}: {newest.get('detail', 'no detail')}"
    classes, tests = newest.get("classes") or {}, newest.get("tests") or []
    absent = [n for n in names if (n not in tests if _is_test(n) else
                                   not classes.get(n) or classes[n].get("passed", 0) < 1 or classes[n].get("failed", 0))]
    if absent:
        return f"{suite_name}: its result doesn't show these passing: {', '.join(absent)}"
    return None


def failing(root: Path, manifest: Dict[str, str]) -> List[str]:
    """Suites whose newest result for these very sources is a failure: they void a stamp given before it."""
    out = []
    for suite in SUITES:
        sha = inputs_sha(suite, root, manifest)
        exact = [r for r in results_for(suite, root, sha) if r.get("inputs") == sha]
        if exact and exact[-1].get("passed") is not True:
            out.append(suite.name)
    return out


def not_passing(root: Path, manifest: Dict[str, str]) -> List[str]:
    """Suites the gate would refuse now."""
    out = []
    for suite in SUITES:
        sha = inputs_sha(suite, root, manifest)
        names = tuple(sorted({n for r in REQUIREMENTS for n in r.needs.get(suite.name, ())}))
        if problem(suite.name, names, results_for(suite, root, sha), sha):
            out.append(suite.name)
    return out


# --- obligations ------------------------------------------------------------------------------

def _sample(suite: str, names: Tuple[str, ...], sha: str) -> dict:
    return {"schema": SCHEMA, "suite": suite, "inputs": sha, "passed": True, "recorded_at": "2026-01-01T00:00:00Z",
            "classes": {n.split("/")[0] if _is_test(n) else n: {"passed": 1, "failed": 0} for n in names},
            "tests": [n for n in names if _is_test(n)]}


def _control(requirement: Requirement, root: Path, manifest: Dict[str, str],
             check: Callable = problem) -> Control:
    """A good result must be accepted, and refused once it is missing, stale, failed or short of a class."""
    let_through = []
    for name, names in requirement.needs.items():
        suite, sha = BY_NAME[name], inputs_sha(BY_NAME[name], root, manifest)
        good = _sample(name, names, sha)
        edited = dict(manifest)
        first = next((p for p in sorted(manifest) if p.startswith(suite.inputs)), None)
        if first:
            edited[first] = "0" * 64
        short = dict(good, classes={k: v for k, v in list(good["classes"].items())[1:]}, tests=good["tests"][1:])
        refused = {
            "missing": check(name, names, [], sha),
            "stale (one input edited)": check(name, names, [good], inputs_sha(suite, root, edited)),
            "failed": check(name, names, [good, dict(good, passed=False)], sha),
            "without a named class": check(name, names, [short], sha),
        }
        let_through += [f"{name} {kind}" for kind, why in refused.items() if not why]
        if check(name, names, [good], sha):
            let_through.append(f"{name} refused although good")
    return Control("a missing, a stale and a failed result, and one without a named class", not let_through,
                   f"all refused for {', '.join(requirement.needs)}" if not let_through
                   else "wrongly judged: " + ", ".join(let_through))


def recorded_suites(root: Path, manifest: Dict[str, str]) -> List[Result]:
    results = []
    known = {s.name: (inputs_sha(s, root, manifest), None) for s in SUITES}
    known = {name: (sha, results_for(BY_NAME[name], root, sha)) for name, (sha, _) in known.items()}
    for requirement in REQUIREMENTS:
        wrong, proof = [], []
        for name, names in requirement.needs.items():
            sha, rows = known[name]
            why = problem(name, names, rows, sha)
            if why:
                wrong.append(f"{why}. Run: Scripts/verify-gate --record-client {name}")
            else:
                newest = [r for r in rows if r.get("inputs") == sha][-1]
                proof.append(f"{name} {newest.get('from', '?')} {newest.get('recorded_at', '?')}")
        results.append(Result(requirement.id, TIER, not wrong,
                              " | ".join(wrong) if wrong else f"{requirement.what} ({'; '.join(proof)})",
                              _control(requirement, root, manifest), suite="recorded"))
    return results


# --- are the inputs everything the suite depends on? ------------------------------------------

def _project_paths(root: Path, suite: ClientSuite) -> List[str]:
    """Every source path of the XcodeGen project's targets this suite builds, from the repository root."""
    text = (root / suite.project).read_text()
    out = [suite.project]
    for block in re.split(r"(?m)^(?=  \w+:\s*$)", text.split("\ntargets:\n", 1)[1]):
        head = re.match(r"  (\w+):", block)
        if head and head.group(1) not in suite.unused_targets:
            out += [posixpath.normpath(posixpath.join(posixpath.dirname(suite.project), p))
                    for p in re.findall(r"(?m)^\s+- path: (\S+)", block)]
    return out


def _read_outside(text: str, folder: str) -> List[str]:
    """Repository files a test names by a path that climbs out of its folder."""
    climbs = [posixpath.join(folder, m) for m in re.findall(r"[\"'`]((?:\.\./)+[\w./-]+)[\"'`]", text)]
    for match in re.findall(r"__dirname((?:,\s*\"[^\"]+\")+)", text):
        climbs.append(posixpath.join(folder, *re.findall(r"\"([^\"]+)\"", match)))
    named = re.findall(r"\"((?:Tests/Fixtures|Specs)/[\w./-]*)", text)  # Swift: from the repository root
    return [posixpath.normpath(p) for p in climbs] + [posixpath.normpath(p) for p in named]


def _covers(inputs: Tuple[str, ...], path: str) -> bool:
    return path in inputs or (path + "/").startswith(inputs)


def uncovered_inputs(root: Path, suite: ClientSuite, manifest: Dict[str, str]) -> List[str]:
    """What the suite compiles or reads that an edit could change without making its result stale."""
    used = _project_paths(root, suite) if suite.project else []
    tests = [p for p in manifest if p.endswith((".swift", ".ts", ".tsx", ".mts"))
             and (p.startswith(WINDOWS) if suite.name == "windows-tests" else "/Tests" in p and _covers(tuple(
                 u if u.endswith(".swift") else u + "/" for u in used), p))]
    for path in tests:
        if (root / path).is_file():
            used += [p for p in _read_outside((root / path).read_text(errors="replace"), posixpath.dirname(path))
                     if (root / p).exists()]
    return sorted({p for p in used if not _covers(suite.inputs, p)})


def unfingerprinted(suite: ClientSuite, included: Callable[[str], bool]) -> List[str]:
    """Inputs the stamp's own fingerprint leaves out: an edit there would reuse the old stamp."""
    return [p for p in suite.inputs if not included(p + "x.ts" if p.endswith("/") else p)]


def inputs_complete(root: Path, manifest: Dict[str, str]) -> Result:
    from dataclasses import replace
    missing = [f"{s.name}: {p}" for s in SUITES for p in uncovered_inputs(root, s, manifest) + unfingerprinted(s, fingerprint.included)]
    familiar, windows = BY_NAME["familiar-tests"], BY_NAME["windows-tests"]
    broken = {
        "Familiar without the shared sources": uncovered_inputs(root, replace(
            familiar, inputs=tuple(i for i in familiar.inputs if i != "Clients/CantripIOS/Sources/")), manifest),
        "Windows without the shared turn fixtures": uncovered_inputs(root, replace(
            windows, inputs=tuple(i for i in windows.inputs if i != "Specs/turn-events/")), manifest),
        # The fingerprint until 2026-12-23: an edited Windows client kept its stamp.
        "a fingerprint without the Windows client": unfingerprinted(
            windows, lambda p: fingerprint.included(p) and not p.startswith(WINDOWS)),
    }
    unseen = [k for k, found in broken.items() if not found]
    return Result("gate-client-inputs-complete", "GOVERNANCE", not missing,
                  f"the key of each of {len(SUITES)} client suites covers what it compiles and reads, and the stamp covers it too"
                  if not missing else "an edit here would keep an old result: " + ", ".join(missing),
                  Control("; ".join(broken), not unseen,
                          "each reported" if not unseen else "not reported: " + ", ".join(unseen)))


# --- recording --------------------------------------------------------------------------------

def _keep(root: Path, row: dict) -> None:
    store._write(_local_path(row["suite"], row["inputs"]), row)
    if row["passed"] is not True:
        return  # a failure stays on this Mac: it is re-run, not shipped
    rows = [r for r in committed_results(root)
            if not (r.get("suite") == row["suite"] and r.get("inputs") == row["inputs"])] + [row]
    kept: List[dict] = []
    for name in sorted({str(r.get("suite")) for r in rows}):
        mine = sorted((r for r in rows if r.get("suite") == name), key=lambda r: str(r.get("recorded_at")))
        kept += mine[-KEEP_PER_SUITE:]
    path = root / RESULTS
    path.write_text("".join(json.dumps(r, sort_keys=True, separators=(",", ":")) + "\n" for r in kept))


def _row(suite: ClientSuite, sha: str, passed: bool, detail: str, origin: str, counts: dict) -> dict:
    classes = {name: {k: v for k, v in c.items() if v or k != "skipped"} for name, c in (counts.get("classes") or {}).items()}
    passed_tests = set(counts.get("passed") or [])
    return {"schema": SCHEMA, "suite": suite.name, "inputs": sha, "passed": passed, "detail": detail,
            "from": origin, "recorded_at": store.now_iso(), "classes": classes,
            "tests": [t for t in required_tests(suite.name) if t in passed_tests]}


def _summary(counts: dict) -> Tuple[int, int]:
    rows = (counts.get("classes") or {}).values()
    return sum(c.get("passed", 0) for c in rows), sum(c.get("failed", 0) for c in rows)


def _xcode() -> str:
    try:
        words = subprocess.run(["xcodebuild", "-version"], capture_output=True, text=True, timeout=30).stdout.split()
        return f", Xcode {words[1]} ({words[-1]})" if len(words) > 3 else ""
    except (OSError, subprocess.TimeoutExpired):
        return ""


def record_run(name: str, root: Path, say: Callable[[str], None], run: Callable = subprocess.run) -> bool:
    """Runs the suite through Scripts/cantrip-verify and keeps what its report says."""
    suite = BY_NAME[name]
    sha = inputs_sha(suite, root, fingerprint.manifest(root))
    say(f"[verify-gate] running client suite {name} (cantrip-verify run {suite.feature}) for inputs {sha[:12]} ...")
    with tempfile.TemporaryDirectory(prefix="cantrip-client-") as out:
        run([sys.executable, str(root / "Scripts/cantrip-verify"), "run", suite.feature, "--out", out],
            cwd=str(root), stdout=subprocess.DEVNULL)
        report = store._read(Path(out) / f"{suite.feature}-report.json")
    if report is None:
        say(f"[verify-gate] {name}: cantrip-verify left no report; nothing recorded")
        return False
    if inputs_sha(suite, root, fingerprint.manifest(root)) != sha:
        say(f"[verify-gate] {name}: its sources changed while it ran; nothing recorded")
        return False
    counts = report.get("tests") or {}
    good, bad = _summary(counts)
    passed = report.get("ok") is True and good > 0 and bad == 0
    detail = f"{good} passed, {bad} failed" if passed or bad else (
        "the report shows no test that ran" if report.get("ok") else "the run failed before its tests")
    row = _row(suite, sha, passed, detail, f"cantrip-verify {suite.feature}" + ("" if suite.workflow else _xcode()), counts)
    _keep(root, row)
    say(f"[verify-gate] {name}: {'recorded a pass' if passed else 'FAILED'} ({detail}, {report.get('elapsedSeconds', '?')}s)")
    if not passed:
        say(str(report.get("error") or ""))
    return passed


def manifest_at(root: Path, commit: str, inputs: Tuple[str, ...]) -> Dict[str, str]:
    """The suite's part of the manifest as the files are in a commit."""
    listed = subprocess.run(["git", "ls-tree", "-r", "-z", commit], cwd=str(root), capture_output=True, check=True).stdout
    out = {}
    for entry in listed.decode("utf-8", "surrogateescape").split("\0"):
        meta, _, path = entry.partition("\t")
        if path and path.startswith(inputs) and fingerprint.included(path):
            mode, kind, blob = meta.split()
            if kind == "blob":
                data = subprocess.run(["git", "cat-file", "blob", blob], cwd=str(root), capture_output=True, check=True).stdout
                out[path] = hashlib.sha256((b"link:" if mode == "120000" else b"") + data).hexdigest()
    return out


def cantrip_verify(root: Path):
    path = root / "Scripts/cantrip-verify"
    loader = importlib.machinery.SourceFileLoader("cantrip_verify_for_gate", str(path))
    module = importlib.util.module_from_spec(importlib.util.spec_from_loader(loader.name, loader))
    sys.modules[loader.name] = module
    loader.exec_module(module)
    return module


def _gh(root: Path, *argv: str) -> str:
    return subprocess.run(["gh", *argv], cwd=str(root), capture_output=True, text=True, check=True, timeout=300).stdout


def record_ci(name: str, run_id: str, root: Path, say: Callable[[str], None], gh: Callable = _gh) -> bool:
    """Keeps a finished GitHub Actions run's result, if it ran this suite on these very sources."""
    suite = BY_NAME[name]

    def refuse(why: str) -> bool:
        say(f"[verify-gate] {name}: run {run_id} not recorded: {why}")
        return False

    if not suite.workflow:
        return refuse("no GitHub Actions workflow runs this suite")
    if not re.fullmatch(r"\d+", run_id):
        return refuse("a run is named by its number")
    try:
        info = json.loads(gh(root, "run", "view", run_id, "--json", "workflowName,headSha,status,conclusion,event"))
        if info.get("workflowName") != suite.workflow:
            return refuse(f"it is {info.get('workflowName')!r}, not {suite.workflow!r}")
        if info.get("status") != "completed" or info.get("conclusion") != "success":
            return refuse(f"it is {info.get('status')}, {info.get('conclusion') or 'no conclusion'}")
        if info.get("event") == "pull_request":
            return refuse("a pull request run tests a merge, not the commit it names")
        manifest = fingerprint.manifest(root)
        here = fingerprint.digest_of(manifest, suite.inputs)
        there = fingerprint.digest_of(manifest_at(root, info["headSha"], suite.inputs))
        if here != there:
            return refuse(f"STALE, commit {info['headSha'][:12]} has other sources than this checkout")
        counts = cantrip_verify(root).parse_test_counts(gh(root, "run", "view", run_id, "--log"))
    except (OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
        return refuse(f"could not read it ({type(error).__name__})")
    good, bad = _summary(counts)
    if not good or bad:
        return refuse(f"its log shows {good} passed, {bad} failed")
    _keep(root, _row(suite, inputs_sha(suite, root, manifest), True, f"{good} passed, {bad} failed",
                     f"GitHub Actions run {run_id} at {info['headSha'][:12]}", counts))
    say(f"[verify-gate] {name}: recorded run {run_id} ({good} passed)")
    return True


def record(root: Path, names: List[str], runs: List[str], say: Callable[[str], None]) -> int:
    ok = True
    for spec in runs:
        name, _, run_id = spec.partition("=")
        if name not in BY_NAME:
            say(f"[verify-gate] unknown client suite {name!r}; known: {', '.join(BY_NAME)}")
            return 2
        ok = record_ci(name, run_id, root, say) and ok
    if "missing" in names:
        names = [n for n in names if n != "missing"] + not_passing(root, fingerprint.manifest(root))
        if not names:
            say("[verify-gate] every client suite has a passing result for these sources")
    for name in dict.fromkeys(names):
        ok = record_run(name, root, say) and ok
    return 0 if ok else 1
