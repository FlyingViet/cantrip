# Benchmark V2

The [Claude Code follow-up](claude/README.md) has a separate opt-in protocol,
binary directory, 75-attempt checkpoint and report. It never substitutes for
missing Codex comparisons.

This is a new experiment, not an extension of the pilot scores. Do not run live
in CI. Use only synthetic work and the signed-in Codex subscription; no other
provider, purchased credits or overages. Never feed private grader results to
the model. Do not change a task, the grader or a binary during the experiment.

## Frozen protocol

* ARM64 macOS, one worker, `codex-cli 0.177.4`, `gpt-6-luna`, medium effort,
  one **150 s** agent deadline including both turns, compaction, gates and
  repairs. Same initial files, prompts, tool permissions, model and CLI for
  each matched triple. No intervention or approval grants. A fresh git root,
  temporary home, ephemeral thread and new app-server process per attempt.
* **Standalone** talks directly to `codex app-server` (not `exec`, which
  cannot deliver the same live steering). Uses Cantrip's JSON transport and
  tool-event normalization, not its guidance, policy orchestration or checks.
  **Original** and **improved** compile the identical test adapter over `git
  archive` exports of `d6789b05` and `57b155bc` respectively. They run the
  production `CodexBackend` and `MainTabGateEngine` after the two-stage task,
  not the desktop, Home judge or unrestricted user integrations. The driver
  owns the task boundary so it never repairs an intentionally unfinished stage.
  The improved gate runs a separate committed public acceptance script;
  both agents can read it. Repairs consume the same clock and thread.
* 10 independent event-reduction specifications crossed with five follow-up
  output contracts. These are 50 multi-file tasks, **not 50 independent
  domains**. Each requires working code across two messages. The first
  message describes the state machine, the second adds a new transformation.
  Ten cases each require live `turn/steer` on tool start, explicit
  `thread/compact/start` with observed compaction, recovery of a real
  interrupted synthetic shard build, reconciliation of two concurrent worker
  outputs, or compatibility-manifest adherence. Workers run during fixture
  preparation, not on the timed path. This exercises the resulting recovery
  and coordination contracts, not a desktop restart or independent LLM workers.
* Ambiguity review: epochs are nonnegative, order and ties are specified,
  zero limits and zero-valued keys are intentional, lower median is explicit,
  and `down` scope, empty keys, ping flush and final flush are specified per
  family. Sorted keys use Python string order. No implicit extra repair input.
* Seed 710321, three rounds per split. Each arm appears once in each ordinal
  position per task; all six orders appear 25 times. Eight families (360
  attempts) first, then two frozen holdout families (90). Controls exercise
  the holdout oracle but **no model trials** on holdout precede scoring.
  No adaptive tuning. The unscored smoke family is disjoint from all ten.
* Offline checker uses the original restricted, read-only Python worker with
  expected answers outside that worker. A separate grouped oracle supplies
  expected results, while imperative reference edits validate it. Every
  workspace is checked for out-of-scope changes and exact receipt contents.
  The controller checks preserved empty input, public example, 18 private
  inputs, exact JSON values and input preservation. A zero exit or DONE alone
  never passes. The pre-repair snapshot is graded after model exit.
* `subscription()` enforces the original login, model/effort, no-extra-credit
  and **95%** usage stops. Disk floor 20 GiB before each attempt. Infrastructure
  failures stop unscored; after resolving them resume using the same command.
  A timed-out attempt consumes its budget and is scored failed, not retried.
  A `pending` key after interruption requires inspection before explicit
  `--resume-pending` (the original may have consumed quota).

## Reproduction

From the repository root, on a Mac with the pilot prerequisites. Check host
headroom and subscription capacity first. Build on the mini only, ≤4 jobs.

```sh
python3 -B Scripts/coding-pilot/v2/test_v2.py
python3 -B Scripts/coding-pilot/v2/build.py
python3 -B Scripts/coding-pilot/v2/benchmark.py controls
# Live only, with explicit approval:
python3 -B Scripts/coding-pilot/v2/benchmark.py smoke --subscription-only
python3 -B Scripts/coding-pilot/v2/benchmark.py run --subscription-only
python3 -B Scripts/coding-pilot/v2/analysis.py .build/benchmark-v2/results.json
```

The experiment revalidates binary and source pins on resume. Archive the
checkpoint before cleaning `.build`. Builds may not be byte-reproducible
between toolchains; start a new experiment rather than merge unlike pins.
The checkpoint contains counters, identifiers for synthetic tasks and digests,
not prompts, candidate edits, tool output, replies or account data. Capture
only **reported** token usage. A zero usage event during compaction is not
evidence of free inference. Setup includes native thread creation; Cantrip
starts it lazily during the first request. TTFT is measured at request dispatch
and may include that startup. Elapsed time is the fair end-to-end comparison,
not a causal estimate of harness overhead. Interrupted builds, compaction and
retries should be interpreted with sample counts, not as additive time slices.
