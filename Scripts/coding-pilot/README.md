# Paired coding pilot (macOS)

[Benchmark V2](v2/README.md) freezes this original harness alongside standalone
Codex and the improved harness. The historical 120 attempts are not rescored.

This is an **opt-in live** comparison, not part of `cantrip eval run --suite all`,
`--suite coding`, CI, or the default test suite. The three history-based coding
replays remain separate: they check out real source and must not be used as
fixtures for this comparison.

**2026-12-14 run:** [scoreboard and paired estimates](RESULTS.md) ·
[machine-readable checkpoint](results.json). The benchmark implementation is
`d6789b05` on top of the `cantripBase` recorded at launch. The checkpoint
includes SHA-256 pins for the measurement code and each snapshot. Recreate the
report without authentication, Xcode or inference:

```sh
python3 -B Scripts/coding-pilot/report.py Scripts/coding-pilot/results.json
```

### What failed in the pilot

Native Codex passed 57/60, Cantrip 55/60. This is not a demonstrated throughput
advantage for either path: Cantrip used 3.6% less agent time but verified two
fewer solutions. It used 0.7% more total tokens, or about 63,338 tokens per
verified attempt versus 60,676 native, including failed attempts and cache hits.
Only four pairs disagreed. Cantrip led on the first round, then dropped from
20 to 18 to 17 solves; native scored 19 in each. First-round success alone
would have given the opposite impression.

The failed private probes identify the following behaviors, not internal
reasoning or root causes in discarded solutions:

- **handoff-state:** four failures across both arms on a higher-epoch heartbeat
  between a completed and a newly queued task. The heartbeat must not advance
  the epoch. One native attempt also failed the stale completion/heartbeat case.
- **safe-revert:** both missed the same third-round case: restore a deleted
  empty file, remove a new file and preserve another edit in one operation.
- **context-budget:** Cantrip missed the zero-budget case with over-budget
  pinned notes and an empty unpinned note. This boundary deserves a more explicit
  spec; dropping that disagreement alone halves the observed two-solve gap.
- **frozen-facade:** Cantrip missed preserving a backtick span immediately
  adjacent to text on both sides.

Every failure ended in an explicit DONE claim. All 60 Cantrip public checks
passed, including the five private failures, so adding more retries alone
would not have corrected these misses. Test a richer public gate on new
examples before increasing retry budgets. Sixteen tasks passed every attempt
in both arms; a harder follow-up should include real process recovery and
multi-turn context pressure rather than extrapolating from this near-ceiling pilot.

## Running a new comparison

From the repo root, use a Mac with Xcode, Python 3.9+ at the Xcode path,
Python 3.10+ as `python3`, and the signed-in standalone Codex CLI at
`~/.local/bin/codex`. Check local headroom before building. The live commands
use the current ChatGPT subscription. **Only the tools and graders are offline**:
the Codex service receives the synthetic task, model context and tool output.

```sh
swift test -j 2 --filter 'CodingPilotXCTests/testPilotContracts|HarnessTelemetryAndEvalXCTests'
python3 -B Scripts/coding-pilot/test_pilot.py
python3 -B Scripts/coding-pilot/run.py controls

# Explicit live opt-in. The two smoke attempts are not in the 120.
python3 -B Scripts/coding-pilot/run.py smoke --subscription-only
python3 -B Scripts/coding-pilot/run.py run --subscription-only
python3 -B Scripts/coding-pilot/report.py .build/coding-pilot/results.json --out .build/coding-pilot/report.md
```

`run` also enforces the controls and smoke pair when starting from scratch.
Repeat the same command to resume on the same checkout, binaries and settings.
The controller serializes runs, atomically replaces the checkpoint after each
grade, and records `pending` before launch. Completed attempts are immutable on
resume, including failures and timeouts. A pending attempt may have consumed
quota; inspect the cause before resuming. Authentication, quota, pin, malformed
telemetry or infrastructure failures stop the run rather than counting as
solutions or retrying on a different provider. No credit purchase, overage,
API-key fallback or alternate model route is configured. Stop at 95% usage of
any reported subscription window or if extra credits are detected. Use a new
`--checkpoint PATH` for a new experiment. Archive the checkpoint before cleaning
`.build`. A partial report never estimates the full treatment effect.

## What differs

Both arms get the same `CodingReplayCase` prompt and deterministic Git snapshot,
one fresh process per attempt, 150 seconds **total**, `gpt-6-luna` at medium,
one worker, and the same named restricted-read, no-network Codex tool profile.
No user shell configuration, plugins, shared MCP, web search, memory, resume,
parallel agents, elevated permissions or interactive approvals. A temporary
Codex profile links only the CLI's existing login and rules; the driver never
reads or serializes credential contents. The read/write and loopback/Unix socket
canaries use synthetic sentinels before attaching the login. Trial state lives
in a temporary home under the checkout's ignored `.build`, not the running
Cantrip host. Raw replies, generated code, tool output and policy contents are
not recorded in the checkpoint.

| Native | Cantrip |
|---|---|
| `CodingReplayCLIExecutor` builds native `codex exec --json --ephemeral` arguments and parses usage. One CLI task; no developer prompt injection, automatic host check or repair. | Production `CodexBackend` opens an ephemeral `codex app-server` thread, checks its provider/model/effort/profile, applies `ReplyVisibility` guidance and collects streamed tool/usage events. `MainTabGateEngine` snapshots the repo, detects edits, checks the committed gate against tampering and agent policy, runs the public example in offline Seatbelt, compacts diagnostics and sends up to two bounded repairs in the same thread, stopping on repeated failure signatures. |

This measures the **isolated gated coding path**, not the running desktop app,
unrestricted personal integrations, or a full Home delegation tree. The XCTest
driver replaces the UI queue and restricts system guidance to avoid leaking
host context. The Home model-based Done When judge is excluded: the router
doesn't support tool-free Codex and another provider would confound the result.
The exact CLI/model request is pinned; neither server-side weight changes nor
provider prefix caching can be controlled. Cached input is reported separately.

## Workload and interpretation

`cases.py` holds the historical commit anchors, synthetic Python contracts,
broken originals, independent reference edits and private probes. No historical
source or Git objects are copied. Three rounds shuffle all tasks with seed 143,
alternating which arm goes first in adjacent matched pairs. Prompt and fixtures
are identical within each pair. Recovery uses simulated interruption, clocks
and replay gaps, not multi-hour production jobs; orchestration tests dependency
and worker planning, not access to real hardware. The two performance cases
use line-event ceilings on the pinned interpreter, not wall-clock microbenchmarks.

The model sees one public example (`./check`) and any fixture-local resources.
The hidden grader runs **after** the agent exits, with expected results outside
the read-only worker. It checks regression behavior, example, hidden edge cases,
input preservation, artifact contents and edit scope. It never rewards a zero
exit code alone. A failed regression means a previously working behavior was not
preserved; a scope failure can preclude grading. An artifact verifies output,
not proof of the exact tool used. Never feed hidden failures into a repair.

Interpret throughput together with solve rate, not as a speed-only contest.
First independent trial and solves without automatic repair are separate.
Tool counts are completed CLI command/edit/tool items versus unique streamed
Cantrip tool activity IDs; host gates are counted separately. Retries are
orchestrator repair turns, not transport-level retries. `STATUS: DONE` is a
conservative explicit claim rule, not a semantic review. Human interventions
are zero by construction; approval violations are observed grants or unchecked
actions, not a comprehensive audit of every subprocess. USD billing is unavailable
and never imputed from token counts. Resample whole task blocks rather than
treating three repetitions as independent problems. A small synthetic pilot
cannot establish general statistical superiority.
