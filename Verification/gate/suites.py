"""The slow parts of the gate: TLC, the Swift recorders and suites, `make check`.

Each suite names the files it depends on. Its result (verdict plus the artifacts the Python
obligations read) is cached under a hash of those files, so an edit elsewhere doesn't re-run it.
"""

from __future__ import annotations

import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from pathlib import Path
from typing import Callable, Dict, Optional, Tuple

from . import fingerprint, store

SWIFT_FILTER = "|".join([
    "VerificationTraceXCTests", "VerificationStampXCTests", "ChildTabMergeFuzzXCTests",
    "RemoteSSECatchUpPlanXCTests", "RemoteSSEResyncXCTests", "MCPRelayBackendIdentityXCTests",
    "LogWriteFailureXCTests", "EngineRecoveryXCTests", "FamiliarTeamMessageTotalXCTests",
    "FamiliarRoundUpXCTests", "StateReadConnectionXCTests", "StreamedDeltaXCTests",
    "LogKeptFileXCTests", "EngineStartXCTests", "UpcomingMachineReadsXCTests",
    "RemoteStaticPageXCTests", "StreamAppendXCTests",
    "FamiliarApprovalXCTests", "HomeSpacePublishingXCTests", "HostCommandCallerXCTests", "HandoffProvedLaterXCTests", "SpecialistAgentsXCTests",
    "HomeFTS5RetrievalXCTests", "ContextCheckpointXCTests", "SteeringNoteDeliveryXCTests", "DeployHoldXCTests",
    "ReleaseTrainXCTests", "ChildTabTrainXCTests", "DoneWhenGradingXCTests", "DoneWhenEvidenceXCTests", "DoneWhenLandingXCTests",
    "HandoffDependencyXCTests", "HandoffReleaseXCTests", "ChildTabWaitQueueXCTests", "ClosedTabUpcomingXCTests", "ChildTabKeepOpenXCTests",
    "SmartTierRoutingXCTests", "HomeRunBlobCleanupXCTests", "StorageUpkeepMainThreadXCTests", "TemporaryFolderSweepXCTests", "ApprovedDeletionXCTests", "SimulatorPoolIdleXCTests",
    "MainThreadWorkXCTests", "GatesApprovalXCTests", "GateBusyLimitXCTests", "GateBuildStepXCTests", "GateTimedOutXCTests", "GatePackageClonesXCTests", "SavedTabCommandsXCTests", "TranscriptSaveXCTests", "RemoteSnapshotPublishXCTests",
    "TabModelCLIXCTests", "TabChecksXCTests",
    "TurnContractConformanceXCTests", "BackendCheckpointConformanceXCTests", "ReplyCheckpointsXCTests",
    "ClusterParityXCTests", "ClusterKernelXCTests", "ClusterKernelLogXCTests", "ClusterStandbyXCTests", "ClusterStandbyTwoDevicesXCTests", "ClusterStoreXCTests", "ClusterStoreSimulationXCTests", "ClusterTraceXCTests", "ClusterRecoveryTraceXCTests", "ClusterVotersXCTests", "ClusterVotersTwoDevicesXCTests", "ClusterClientsXCTests", "ClusterClientKeysXCTests", "ClusterClientsTwoDevicesXCTests", "ClusterTakeoverXCTests", "RemoteLANTokenXCTests", "RemoteLANClientKeysXCTests", "ClusterHostXCTests",
    "MainThreadWatchXCTests", "ProcessRunnerInputXCTests",
    "ClusterDevicesPageXCTests", "ClusterSettingsXCTests", "SingleDeviceSettingsParityXCTests",
    "AgentWindowsXCTests", "VoiceDisplayXCTests", "VoiceDisplayRelayXCTests", "AnswerDisplayXCTests", "VoiceFoodXCTests", "NearMeTextXCTests", "UberEatsCardAddressXCTests",
    "HomeCalendarXCTests",
    "ClusterPAKEXCTests", "ClusterAdoptionXCTests", "ClusterAdoptionHostXCTests", "AppAttestXCTests", "ActionCardFromAnywhereXCTests",
    "OpenApprovalsXCTests", "WaitingPromptsWebXCTests",
    "ClusterTwoDevicesXCTests", "ClusterWorkspaceXCTests", "ClusterTabRulesXCTests", "ClusterMemoryXCTests",
    "ClusterServicesXCTests", "ClusterServicesTwoDevicesXCTests", "ClusterToolsTwoDevicesXCTests", "ClusterHomeCopyXCTests", "ClusterHomeCopyTwoDevicesXCTests", "MCPSharedProcessXCTests", "ClusterWebSettingsXCTests",
    "ClusterUpgradeXCTests", "ClusterUpgradeRolloutXCTests", "ClusterContractXCTests",
    "AntigravityCachedTokensXCTests", "AnswerOnlyCommandsXCTests",
    "ClaudeTurnCostXCTests",
    "ClaudeHomeBackgroundXCTests",
    "BackendContractXCTests",
    "SpendingGuardrailXCTests", "MessageRuleXCTests", "PublicPushScanXCTests", "FirewallExitStatusXCTests",
    "SmartTierClassifierCostXCTests", "WatchInternetRouteXCTests", "PairingTokenReplacementXCTests", "BackendSignInXCTests",
    "FailoverSummaryXCTests", "HomeUnsavedRecordsXCTests", "RefusedWaitNoticeXCTests", "MuseDemoXCTests", "MaintenanceCommandExitXCTests",
])
TRACE_FILES = ("limit_classification.json", "replay_window.json", "sse_traces.json", "failover_traces.json",
               "prompt_traces.json", "relay_decisions.json", "relay_traces.json", "log_write_failures.json",
               "engine_recovery.json", "familiar_roundups.json",
               "familiar_approvals.json", "space_publishing.json", "host_command_caller.json", "handoff_proved_later.json", "cluster_join.json", "context_checkpoints.json",
               "turn_contract.json", "model_scoped_limits.json", "reply_checkpoints.json", "backend_contract.json",
               "harmless_commands.json", "spending_commands.json",
               "message_reads.json", "message_sends.json", "push_scans.json", "firewall_exit_status.json", "firewall_exit_status_blocked.json", "lease_traces.json", "standby_traces.json", "recovery_traces.json")


@dataclass
class Suite:
    name: str
    title: str
    inputs: Optional[Tuple[str, ...]]  # path prefixes; None: every fingerprinted file
    run: Callable[[Path, Path], dict]
    referenced: bool = False  # run only with --full; shown, never required for the stamp


def _run(command, cwd: Path, log: Path, env: Optional[dict] = None, timeout: int = 3600) -> int:
    log.parent.mkdir(parents=True, exist_ok=True)
    merged = dict(os.environ, PYTHONDONTWRITEBYTECODE="1")
    merged.update(env or {})
    with open(log, "w") as handle:
        handle.write("$ " + " ".join(command) + "\n")
        handle.flush()
        try:
            return subprocess.run(command, cwd=str(cwd), stdout=handle, stderr=subprocess.STDOUT,
                                  env=merged, timeout=timeout).returncode
        except subprocess.TimeoutExpired:
            handle.write(f"\n[verify-gate] timed out after {timeout}s\n")
            return 124
        except OSError as error:
            handle.write(f"\n[verify-gate] could not start: {error}\n")
            return 127


def _tail(log: Path, lines: int = 25) -> str:
    try:
        return "\n".join(log.read_text(errors="replace").splitlines()[-lines:])
    except OSError:
        return ""


def run_tlc(root: Path, work: Path) -> dict:
    out = work / "formal"
    out.mkdir(parents=True, exist_ok=True)
    log = work / "tlc.log"
    code = _run(["bash", "Scripts/check-formal.sh"], root, log,
                env={"CANTRIP_FORMAL_OUT_DIR": str(out), "TLC_WORKERS": "4"})
    summary = {}
    try:
        summary = json.loads((out / "tlc-summary.json").read_text())
    except (OSError, ValueError):
        pass
    return {"passed": code == 0 and bool(summary.get("specs")), "exit": code,
            "detail": f"{len(summary.get('specs', []))} specs model-checked, "
                      f"{len(summary.get('negativeControls', []))} broken variants rejected",
            "artifacts": {"summary": summary}, "log_tail": "" if code == 0 else _tail(log)}


def store_programs(root: Path, work: Path) -> Dict[str, str]:
    """The cluster's real store and witness for the tests with voters, which skip themselves without them.
    Built outside the temporary home, where Go's downloads and the finished store are kept."""
    log = work / "cluster-store.log"
    if _run(["bash", "Scripts/cluster-store", "--env"], root, log, timeout=1200) != 0:
        return {}
    said = re.findall(r"(CANTRIP_(?:STORE|WITNESS)_BINARY)=(\S+)", log.read_text(errors="replace"))
    return {name: shlex.split(path)[0] for name, path in said}


def run_swift_host(root: Path, work: Path) -> dict:
    traces = work / "traces"
    traces.mkdir(parents=True, exist_ok=True)
    log = work / "swift-host.log"
    programs = store_programs(root, work)
    # A temporary home: the recorders and suites never touch the user's Cantrip state. It is removed
    # when they end, time out or are killed, and when this process is.
    code = _run([str(root / "Scripts/with-temp-home"), "swift", "test", "-j", "4", "--filter", SWIFT_FILTER], root, log,
                env={"CANTRIP_VERIFY_TRACE_DIR": str(traces), **programs})
    text = log.read_text(errors="replace") if log.exists() else ""
    classes: Dict[str, Dict[str, int]] = {}
    for match in re.finditer(r"Test Case '-\[\w+\.(\w+) (\w+)\]' (passed|failed)", text):
        entry = classes.setdefault(match.group(1), {"passed": 0, "failed": 0})
        entry[match.group(3)] += 1
    artifacts = {"classes": classes,
                 "temporary_folder_sweep": re.findall(r"^temporary folder sweep.*kept$", text, re.M)}
    missing = []
    for name in TRACE_FILES:
        try:
            artifacts[name] = json.loads((traces / name).read_text())
        except (OSError, ValueError):
            missing.append(name)
    total = sum(c["passed"] + c["failed"] for c in classes.values())
    failed = sum(c["failed"] for c in classes.values())
    return {"passed": code == 0 and not missing and total > 0 and failed == 0, "exit": code,
            "detail": f"{total - failed}/{total} XCTest cases in {len(classes)} classes"
                      + (f"; missing recordings: {', '.join(missing)}" if missing else ""),
            "artifacts": artifacts, "log_tail": "" if code == 0 and not missing else _tail(log, 40)}


def run_witness(root: Path, work: Path) -> dict:
    log = work / "witness.log"
    code = _run(["bash", "Scripts/cluster-store", "--test"], root, log, timeout=1200)
    text = log.read_text(errors="replace") if log.exists() else ""
    ran = {word: len(re.findall(rf"^--- {word}: ", text, re.M)) for word in ("PASS", "FAIL", "SKIP")}
    return {"passed": code == 0 and ran["PASS"] > 0 and not ran["FAIL"] and not ran["SKIP"], "exit": code,
            "detail": f"{ran['PASS']} of {sum(ran.values())} Go tests passed, {ran['SKIP']} skipped",
            "artifacts": {}, "log_tail": "" if code == 0 else _tail(log, 40)}


def run_make_check(root: Path, work: Path) -> dict:
    log = work / "make-check.log"
    # The Swift suite beside this one replays the backend contract; two builds would share one folder.
    code = _run(["make", "check"], root, log, env={"CANTRIP_BACKEND_CONTRACT_IN_GATE": "1"}, timeout=1800)
    return {"passed": code == 0, "exit": code, "detail": "make check " + ("passed" if code == 0 else f"exit {code}"),
            "artifacts": {}, "log_tail": "" if code == 0 else _tail(log, 40)}


def printed(text: str, *starts: str) -> list:
    """Result lines with one of these starts. Suites run side by side, so another one's unfinished line can stand before it."""
    found = (min((at for at in map(line.find, starts) if at >= 0), default=None) for line in text.splitlines())
    return [line[at:] for line, at in zip(text.splitlines(), found) if at is not None]


def run_host_fast(root: Path, work: Path) -> dict:
    log = work / "host-fast.log"
    code = _run(["make", "-k", "-j", "3", "test-host-fast"], root, log, timeout=1800)
    # Negative control: the source lists as they were on 2026-12-22, without the file TabDefaults needs.
    makefile = (root / "Makefile").read_text()
    broken, control_log = work / "Makefile.missing-source", work / "host-fast-control.log"
    broken.write_text(makefile.replace(" Sources/Cantrip/Backends/ClaudeCostLedger.swift", ""))
    caught = (broken.read_text() != makefile
              and _run(["make", "-f", str(broken), "test-cantrip-paths"], root, control_log, timeout=600) != 0
              and "cannot find 'ClaudeCostLedger' in scope" in control_log.read_text(errors="replace"))
    text = log.read_text(errors="replace")
    tab_runner = printed(text, "Session tab runner")
    temp_home = printed(text, "with-temp-home: ", "mktemp and a trap: ")
    return {"passed": code == 0, "exit": code,
            "detail": "Cantrip CI's small host suites " + ("passed" if code == 0 else f"exit {code}"),
            "artifacts": {"missing_source_caught": caught, "tab_runner": tab_runner, "temp_home": temp_home,
                          "indirect_deletes": printed(text, "indirect deletes, ")}, "log_tail": "" if code == 0 else _tail(log, 40)}


# Broken variants of Scripts/mail-refresh, each with the test that must fail on it. None of them touches
# the check of the process's path, so a variant can't reach the real Mail either.
MAIL_REFRESH_BREAKS = (
    ("a frozen Mail is only reported, as before 2026-12-24", "    relaunch_if_frozen\n",
     '    fail "Mail did not accept the refresh request"\n',
     "test_a_frozen_mail_is_relaunched_once_and_the_refresh_succeeds"),
    ("no answer alone is enough", "FROZEN_AFTER=2700", "FROZEN_AFTER=0",
     "test_a_mail_that_wrote_its_index_within_45_minutes_is_left_alone"),
    ("no hourly limit", "RELAUNCH_EVERY=3600", "RELAUNCH_EVERY=0",
     "test_a_second_freeze_within_the_hour_is_not_relaunched"),
    ("any error counts as no answer", '*"(-1712)"*) ;;', "*) ;;",
     "test_missing_automation_permission_never_relaunches"),
)


def run_mail_refresh(root: Path, work: Path) -> dict:
    tests, log = "Tests/MailRefreshTests/test_mail_refresh.py", work / "mail-refresh.log"
    code = _run([sys.executable, tests], root, log, timeout=600)
    source = (root / "Scripts/mail-refresh").read_text()

    def missed(index: int) -> str:
        title, old, new, test = MAIL_REFRESH_BREAKS[index]
        if source.count(old) != 1:
            return f"{title}: nothing to break"
        broken, control_log = work / f"mail-refresh-broken-{index}", work / f"control-{index}.log"
        broken.write_text(source.replace(old, new))
        broken.chmod(0o755)
        failed = _run([sys.executable, tests, f"MailRefreshTests.{test}"], root, control_log,
                      env={"MAIL_REFRESH_SCRIPT": str(broken)}, timeout=300) != 0
        return "" if failed and "FAILED (failures=1)" in control_log.read_text(errors="replace") else title

    with ThreadPoolExecutor(4) as pool:
        accepted = [title for title in pool.map(missed, range(len(MAIL_REFRESH_BREAKS))) if title]
    return {"passed": code == 0, "exit": code, "detail": _tail(log, 1) if code == 0 else f"mail-refresh tests exit {code}",
            "artifacts": {"accepted_breaks": accepted}, "log_tail": "" if code == 0 else _tail(log, 40)}


def _shell_suite(command: str, timeout: int = 5400):
    def run(root: Path, work: Path) -> dict:
        log = work / "referenced.log"
        code = _run(["bash", "-c", command], root, log, timeout=timeout)
        return {"passed": code == 0, "exit": code, "detail": "passed" if code == 0 else f"exit {code}",
                "artifacts": {}, "log_tail": "" if code == 0 else _tail(log, 40)}
    return run


def uncovered_targets(package: str, inputs) -> list:
    """Folders of Package.swift's targets that a suite's cache key doesn't watch: a change there would
    be answered with the result from before it."""
    return sorted(p for p in re.findall(r'path: "([^"]+)"', package) if not (p + "/").startswith(tuple(inputs)))


RUNNER = "Verification/gate/suites.py"
APPLE_CLIENT_INPUTS = ("Clients/CantripIOS/",)
FEATURE_MAP_INPUTS = ("docs/feature-map.json", "Scripts/cantrip-verify")

SUITES = [
    Suite("tlc", "TLC model checking (make check-formal)",
          ("Specs/tla/", "Scripts/check-formal.sh", "Scripts/export_tla_statechart.py"), run_tlc),
    Suite("swift-host", "Swift recorders and host suites (swift test)",
          ("Sources/Cantrip/", "Sources/CantripCluster/", "Tests/DuplexVoiceTests/", "Tests/ClusterHostTests/",
           "Tests/ClusterKernelTests/", "Tests/Fixtures/cluster/", "Package.swift", "Package.resolved",
           "Verification/fixtures/", "Specs/turn-events/", "Scripts/cantrip", "Scripts/with-temp-home",
           "Witness/", "Scripts/cluster-store",  # the tests with voters start both
           RUNNER),  # which suites run: a pass from before one was added doesn't cover it
          run_swift_host),
    Suite("make-check", "make check", None, run_make_check),
    Suite("host-fast", "Cantrip CI's small host suites (make test-host-fast)", None, run_host_fast),
    Suite("witness", "cantrip-witness (go vet, go test)",
          ("Witness/", "Scripts/cluster-store", "Tests/Fixtures/cluster/", RUNNER), run_witness),
    Suite("mail-refresh", "mail-refresh on a stand-in Mail (make test-mail-refresh)",
          ("Scripts/mail-refresh", "Tests/MailRefreshTests/", RUNNER), run_mail_refresh),
    # Referenced suites: simulators and full builds. `--full` runs them; the stamp doesn't need them.
    # Both go through Scripts/cantrip-verify, which leases and releases the simulator.
    Suite("ios-fuzz-and-transcript",
          "Hermes DuplexVoiceFuzzTests, open-tab prompt and recycled transcript rows (cantrip-verify, iPhone simulator)",
          APPLE_CLIENT_INPUTS + FEATURE_MAP_INPUTS,
          _shell_suite("python3 Scripts/cantrip-verify run ios-verification-gate-suites"), referenced=True),
    Suite("watch-fuzz", "CantripWatchTests incl. WatchDuplexFuzzTests (cantrip-verify, Apple Watch simulator)",
          APPLE_CLIENT_INPUTS + FEATURE_MAP_INPUTS,
          _shell_suite("python3 Scripts/cantrip-verify run watch-suite"), referenced=True),
    Suite("make-test", "make test", None, _shell_suite("make test", timeout=7200), referenced=True),
    Suite("feature-map", "Scripts/cantrip-verify list (docs/feature-map.json loads)", FEATURE_MAP_INPUTS,
          _shell_suite("python3 Scripts/cantrip-verify list >/dev/null", timeout=120), referenced=True),
]


def inputs_sha(suite: Suite, manifest: Dict[str, str]) -> str:
    return fingerprint.digest_of(manifest, suite.inputs)


def ensure(suite: Suite, root: Path, manifest: Dict[str, str], use_cache: bool, progress=print) -> dict:
    """The suite's result for the current inputs: from the cache, or by running it now."""
    sha = inputs_sha(suite, manifest)
    if use_cache:
        cached = store.read_suite(suite.name, sha)
        if cached and cached.get("passed"):
            return dict(cached, cache_hit=True)
    work = store.cache_root() / "work" / f"{suite.name}-{sha[:16]}"
    shutil.rmtree(work, ignore_errors=True)
    work.mkdir(parents=True, exist_ok=True)
    progress(f"[verify-gate] running {suite.title} ...")
    started = time.perf_counter()
    payload = suite.run(root, work)
    payload["elapsed_s"] = round(time.perf_counter() - started, 1)
    payload["log"] = str(work)
    # Only a pass is ever reused. A failure is kept to be shown (`--ledger`) and is re-run next time.
    store.write_suite(suite.name, sha, payload if payload["passed"] else dict(payload, artifacts={}))
    return dict(payload, cache_hit=False, inputs=sha)


def last_result(suite: Suite, manifest: Dict[str, str]) -> Optional[dict]:
    return store.read_suite(suite.name, inputs_sha(suite, manifest))
