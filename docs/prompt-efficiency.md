# Adaptive prompts and measurement

**Default: baseline.** In Cantrip Agent on iPhone or Duo and in the Mac Settings
window (⌘,), choose **Models → Prompt efficiency → Adaptive Prompts (experimental)**.
You can also search Settings for “adaptive prompts”. In the legacy Mac panel,
look below **Backend** or open **Efficiency & Evals**. All switches use the same
Mac preference, `adaptivePromptConstruction`. The paired client reads the
authenticated settings manifest and saves with its revision. If the Mac
doesn't advertise the field, update Cantrip on the Mac. A rejected write shows
the error and reloads the host value; there is no device-local fallback.

Turn it off to restore baseline on the next request. This is independent
of Smart Tier routing. It neither picks a
provider nor changes permissions, tools, verification requirements or the
stored transcript. It applies at the Mac host, including requests from paired
clients. It is not a new setting on independent Windows hosts.

## Selection

The dispatcher evaluates the actual route after privacy checks. Evidence from
one route is not used for another. An observation must come from a successful
single-dispatch turn in this tab with the same provider, model, effort, tools
and capacity settings. The smaller of the observed limit and catalog input
limit is used when both exist. Capacity alone never grants a more aggressive
profile. A small residual budget disables cloud specialization.

| Eligible route and evidence | Treatment with the switch on |
|---|---|
| Claude Code `claude-sonnet-5-5`, medium, tools available | Concise project prompts and standalone handoffs. Previous synthetic tool, steering and compaction work passed, not a general claim of superior reasoning. Collapse repeated assistant paragraphs only within a selected, clipped replay. |
| Codex `gpt-6-luna`, medium, tools available | Guided coding requests. The original pilot missed boundary cases despite green examples. Keep steps self-contained, include an example of a boundary check when appropriate, and keep all acceptance criteria. No assumption of reliable pointer recall. |
| Copilot `gpt-6.3-astra`, `gemini-4-neon`, `claude-sonnet-5.5` | After ≥80% measured cache reuse on the previous matching route, keep the system prefix unchanged and sort the note catalog deterministically. Context deltas still require Home's existing session checks. Below the threshold or without usage data: baseline. |
| Bounded local Home routes | Preserve the no-tools system rules, reserve 4,096 tokens for generation, and count tool definitions before fitting tool histories. Only under pressure, prefer matching task/tab labels before dropping trailing entries. Equal tool results can point to an earlier result in the same outgoing copy; the read still executes. |
| Unknown versions, unsupported efforts, ambiguous follow-ups, explicit history, slash commands, attachments, exact output formats | Conservative baseline. No assumption of structured-output, image handling or long-context accuracy based on a family name. The bounded local tool path can fold duplicate results without editing the required protocol. |

Project guidance and CORE memory are not summarized. The experimental catalog
keeps filenames, stale flags, IDs, paths, marked-up titles and the retrieved
excerpts with their provenance. Without a warm prefix it also keeps matched
titles. The stable part of scheduled prompts stays ahead of changing data.
The existing FTS5 relevance and private-session exclusions, lazy MCP tool
lookup and stale-output guards remain in force. A changed file is never
served from a read cache. Within one request, identical paragraphs point
to an earlier numbered answer and paragraph. Code fences, clipped paragraphs
and stale-output notices are not folded. Missing older content stays behind
its existing transcript or rerun pointer, including after a model switch.

For example, the development handoff changes these parts only:

```text
Before:
(Handed off by Cantrip Home. This tab can't see the Home conversation, so this message carries everything needed.)
Context:
- Patch src/Queue.swift
- Revision R-147
- Patch src/Queue.swift
When you finish, end your final reply with the outcome in one or two sentences; Cantrip Home reads it to report back.

Concise:
(Handed off by Cantrip Home. Standalone; no inherited chat.)
Context:
- Patch src/Queue.swift
- Revision R-147
End with the outcome and proof or blocker in 1–2 sentences for Home.

Guided ending instead:
Check each criterion, including a boundary. End with 1–2 sentences for Home: outcome, proof or blocker.
```

Both keep `Goal: Fix the Juniper queue for empty keys`, the constraints
`No remote writes` and `Preserve empty files`, `Depends on: restore-R-147`,
the user's quote `Never publish the result.` and `Done when: Reproduce, then
pass QueueTests.testEmptyKey`. The generated headers of incidents and
specialist-specific reporting instructions are not rewritten.

## Reading the metrics

`cantrip telemetry prompts --days 7 [--json]` groups like-for-like requests;
`cantrip telemetry turns --days 7 --json` includes the choice and reason,
numeric `profile.prompt.dispatches` and `profile.prompt.calls`. A call's
zero-based `dispatchIndex` points to its composition, not a claim that the
entire message was billed anew on each model call. Details are bounded at
12 dispatches and 64 calls; omissions are counted. Turn-level usage totals
remain independent of that cap.

* **Measured:** provider-reported usage. Uncached = input including cache
  reads − cached input, only for valid pairs. Weighted cache reuse uses the
  same rows for numerator and denominator. Cost in uncached tokens per
  verified outcome includes unsuccessful work, excludes informational
  turns, and is unavailable if work data is incomplete or no work verified.
  Comparison groups exclude fallback and mixed dispatches. A completed
  backend response does not count as a verified result.
* **Estimated:** the message as assembled by Cantrip, its user and added
  portions, memory, retrieval, project guidance, handoffs, replay and
  observed tool output. Components may overlap. A generated handoff counts
  as host input rather than new typing at the destination. Estimates use
  about four characters per token (four bytes for serialized tool payloads);
  local window fitting uses the more conservative `HomeLocalProfile` budget.
  A repeated read needs the same input and observed output within the turn.
  Tool text, paths, prompts, and transient comparison hashes aren't exported.
* **Coverage:** Copilot can report separate system, tool-schema and conversation
  counts and first streamed token time. Claude content-block events are
  deduplicated by message ID, with final output totals from the turn result.
  Codex reports `last` usage updates separately from turn totals. Local
  OpenAI-compatible endpoints vary in usage reporting. Aggregate-only
  backends are not divided into fictional calls. Provider-owned prefixes,
  native tools and retained conversation are only partially observable.
  No cache miss is attributed to a particular section.

## Separate offline experiment

```sh
python3 -B Scripts/prompt-efficiency.py
python3 -B Scripts/prompt-efficiency.py --holdout
CANTRIP_TAB_TEST_ONLY=prompt-efficiency make -j 3 test-session-tabs
```

The Swift test runs the production selector and renderer on synthetic inputs.
A separate Python grader checks required evidence, provenance, recall and
exact-format invariants and rejects deliberately broken controls. Within a
pair the model label, effort, task, history, tool availability and 16,384-token
input ceiling are identical. Copilot exercises a simulated warm-cache condition,
not a live cache hit. The holdout uses separate ledger/recovery tasks after
freezing the selector and grader. No candidate model, user transcript, paid
inference or Benchmark V2 checkpoint is used.

| Policy | Development estimated reduction | Holdout baseline → adaptive estimates | Holdout reduction (95% paired interval) |
|---|---:|---:|---:|
| Claude Code / Sonnet 5.5 | 28.40% | 5,489 → 4,289 | 21.86% (8.52–33.48%) |
| Codex / GPT-6 Luna | 13.24% | 5,489 → 4,795 | 12.64% (5.20–19.95%) |
| Copilot / Gemini 4 Neon | 31.25% | 5,489 → 4,129 | 24.78% (11.98–36.04%) |
| Copilot / GPT-6.3 Astra | 31.25% | 5,489 → 4,129 | 24.78% (11.39–35.84%) |
| Uncalibrated ACP control | 0% | 5,489 → 5,489 | 0% |

Each row uses 10 tasks per split, including unchanged protected requests.
Intervals resample whole paired tasks 5,000 times (seed 568); sharing a
policy or task across rows is not independent model evidence. On each split,
100/100 prompt checks passed and 100/100 damaged controls were rejected.
Six additional paired local 8K budget checks retained the named tab 6/6 in
both modes in each split. The holdout median builder took 0.93–1.89 ms;
that is not time to first token.

**The 30–50% uncached-input goal is unproven.** Prompt preservation is not
task completion. Live correctness, recall, false completions, cache behavior,
end-to-end latency, repeated tool calls, and recovery after actual provider
compaction require a separately approved, subscription-only comparison.
Use fresh matched sessions, counterbalance order, hold model/effort/tools
and resource limits fixed, and grade actual outcomes independently. Do not
enable a new default on size alone or pool data with the previous benchmarks.
