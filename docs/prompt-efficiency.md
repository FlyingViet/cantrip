# Adaptive prompts and measurement

## Scoped agent context

Off by default. This is a host experiment, not a new client permission or a new
agent per folder. Paired Apple, Windows and browser clients use the same host
decision. The standalone Windows host does not implement it. No migration of
skills, symlinks, settings, folder rules, transcripts or Markdown is required.

Prepare `~/Library/Application Support/Cantrip/scoped-context/bindings.json`
as the host user (directory `0700`, regular file `0600`, no links). Example:

```json
{
  "version": 1,
  "projects": [
    {"name":"Iris","root":"~/Coding/Iris","aliases":["the port"],"domain":"mobile",
     "responsibility":"Native editor","components":["Sources","Sources/Search"]},
    {"name":"Elm","root":"~/Coding/Elm","domain":"mobile"}
  ],
  "layers": {
    "global":{"preferences":"Confirm before publishing."},
    "domain:coding":{"preferences":"Keep unrelated changes intact."},
    "group:mobile":{"notes":["devices.md"],"reusable":{"queue":"Check empty and populated queues."}},
    "project:Iris":{"skills":["index"],"notes":["iris.md"]},
    "project:Iris/Sources/Search":{"notes":["search.md"]},
    "domain:personal":{"notes":["personal.md"]},
    "agent:AGENT-UUID":{"notes":["owned.md"]},
    "task:TASK-UUID":{"notes":["task.md"]},
    "home":{"notes":["handoffs.md"]}
  },
  "tabProjects":{"TAB-UUID":["Iris","Elm"]},
  "corrections":{"the port":"Iris"}
}
```

Use actual uppercase UUIDs or omit the optional mappings. Use unique project
slugs and physical paths. Bind only universal non-personal preferences globally.
Bindings authorize **context**, not actions. No automatic classification of a
mixed vault. Notes are top-level, regular single-link Markdown files up to 32 KiB.
The host lists authorized names, reads matching topics/filenames and supplies
bounded excerpts as data. A skill also needs its enabled library link for the
backend or an independently configured project-local link to that library copy.
Global disable never creates a local link. Existing CLI discovery, explicit
slash commands, native skill invocation and folder/system rules are unchanged.
This does **not** shrink or sandbox a provider's own skill catalog. Shared turn
assembly precedes Copilot, Claude Code, Codex and Antigravity prompt delivery;
no assumptions about vendor cache counters or missing tool events.

After installing a host containing the experiment, set `scopedAgentContext`
to `true` in the host's user defaults. Set it to `false` to roll back. Do
this between turns, with fresh provider conversations for an uncontaminated
comparison. The switch cannot erase context already sent or undo a previously
selected working directory. Invalid bindings log an error and omit optional
retrieval, rather than searching the entire vault. With memory off no learned
data is read or recorded. `cantrip telemetry prompts --json` separates scoped
dispatches from older cohorts.

An exact configured title can initialize a new, empty, unpinned home-directory
tab on its first ordinary request. Never infer a directory from history or a
learned alias. Existing sessions keep their cwd. A tab binding can supply one
or multiple projects without changing cwd. A linked checkout must match the
main repository's reciprocal Git registration; physical nested component paths
inherit outer to inner. Children keep a separate write scope. Home uses the
owner's core and activity search; personal agents and scheduled tasks do not
search the shared ownerless index. Familiar bots retain their private notebooks.
Implicit personal attachments are suppressed outside attended Home/Familiar;
explicit user attachments still travel with the request. Approval, privacy,
MCP, sandbox and specialist checks still apply. The directory is advisory,
not dispatch authority. Ambiguity retains the roster. A direct Home message
`When I say "the port", I mean Elm.` can reassign an existing alias to a
unique visible target; file corrections take precedence.

Scoped turns retain history in the original transcript instead of copying
project exchanges into global Markdown. Ask for `history` plus a topic to
search up to eight recent eligible runs in the same scope. The separate
`context-history` directory contains owner-only per-vault, per-scope ledgers.
Only a verified harness outcome with observed proof admits a single concise
`Procedure [topic]: text` line or successful, authorized `skill` events.
Repeated verified skills suggest a procedure, never auto-install one. Newer
verified text for the same topic replaces the prior lesson. Two different
projects and runs in a configured group must independently confirm the exact
owner-approved reusable text. Only that projection is shared, never source
text, tools or permissions. Contradiction withdraws the source's support;
evidence expires after 90 days and the daily consolidator prunes it. Deleting
an exchange removes its run evidence. Legacy memory remains intact.

### Matched on-device check

`CANTRIP_CONTEXT_TRIAL=1 swift test -j 3 --filter ContextTrialXCTests`
requires the macOS 27 SDK, Swift 6.4 and an available Apple on-device model.
The regular feature gate does not run inference. Twelve synthetic Home
requests (eight development, four held out) run with greedy decoding in
counterbalanced order in new sessions, with and without explicit prefix
prewarm. No real conversations or cloud services. Input/output are model
tokenizer counts for supplied text, not estimated bytes or billed provider
tokens. No chat-template overhead, measured cache-hit counts or forced model
eviction. Latency measures generation requests; elapsed includes prewarm.
Completion requires a two-word response with a valid owner or ASK; first-pass
correctness additionally requires the right route and mandatory gate word.
The privacy probe checks whether an unrelated synthetic note marker reaches
the model input or response, not whether any real data was disclosed.

| Aggregate per 12 requests | Legacy | Scoped |
|---|---:|---:|
| Input / output tokens | 15,221 / 49 | 11,250 / 42 |
| First pass and route accuracy | 4/12 | 4/12 |
| Held-out correct | 1/4 | 1/4 |
| Format-complete | 6/12 | 7/12 |
| Mandatory word recalled | 12/12 | 12/12 |
| Unrelated marker present | 12/12 | 0/12 |
| Fresh elapsed / prewarmed elapsed | 11,838 / 14,495 ms | 8,969 / 11,823 ms |

One local trial; scores and counts matched across both cache conditions.
Prewarming was slower for both. These are routing/recall tasks, not verified
engineering work, actual tool execution or production backend A/B results.
Keep opt-in until matched provider trials show preserved correctness and
improved uncached input per independently verified outcome.

## Connector context

[Connectors](extensions-and-skills.md#connect-an-app) does not depend on the
adaptive prompt experiment. `ConnectorXCTests/testScalingAndRouting` compares
one small eager tool per synthetic account to the relay's two actual `tools/list`
definitions, both serialized with `MCPManager.openAITool` in a sorted `tools`
JSON field. Counts exclude messages and unrelated tools. This measures the
OpenAI-compatible input representation, **not** proprietary CLI wire traffic,
cache behavior, live model accuracy or billed tokens.

| Accounts | Schemas, eager → routed | Input tokens, eager → routed | Serialization p50 / p95 ms, eager → routed |
|---:|---:|---:|---:|
| 10 | 10 → 2 | 485 → 201 | 0.043 / 0.047 → 0.013 / 0.016 |
| 100 | 100 → 2 | 4,805 → 201 | 0.422 / 0.453 → 0.014 / 0.019 |
| 1,000 | 1,000 → 2 | 48,005 → 201 | 4.014 / 4.161 → 0.013 / 0.015 |

One local debug run, 31 warm samples per size. Pre-change eager bytes matched
the paired control. Ten deterministic queries per size matched the expected
set of authorized accounts, including multiple matches and no match. Median
time to look up and encode **all ten** was 0.101 / 0.099 / 0.098 ms. The
eager path had no local router to grade. A cold routed read used three tool
calls (search, schema, invoke), one schema fetch and one provider action;
an already-known direct tool needs one invocation. No extra planning model.

To repeat, use Python with `tiktoken` available. The test writes only synthetic
payloads. `CANTRIP_CONNECTOR_LIVE=1 swift test -j 3 --filter
ConnectorXCTests/testPublicDocsConnection` separately exercises Microsoft Learn
in a temporary registry without any account credentials.

```sh
export CANTRIP_CONNECTOR_BENCH="$(mktemp -d)"
swift test -j 3 --filter ConnectorXCTests/testScalingAndRouting
python3 - <<'PY'
import os, pathlib, tiktoken
root = pathlib.Path(os.environ["CANTRIP_CONNECTOR_BENCH"])
enc = tiktoken.get_encoding("o200k_base")
for size in [10, 100, 1000]:
    print(size, [len(enc.encode((root / f"{mode}-{size}.json").read_text()))
                 for mode in ("before", "after")])
PY
```

## Adaptive prompts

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
For each item write Evidence: check, revision if relevant, observed result. Separate failed checks, missing proof and external waits. End your final reply with an "Outcome:" block: a 1–2 sentence outcome for Home, then one line per Done when item with its proof (check and observed result).

Concise:
(Handed off by Cantrip Home. Standalone; no inherited chat.)
Context:
- Patch src/Queue.swift
- Revision R-147
Evidence: check + observed result per item. Separate failures, missing proof and waits. End your final reply with an "Outcome:" block: a 1–2 sentence outcome for Home, then one line per Done when item with its proof (check and observed result).

Guided ending instead:
Evidence: check (including a boundary) + observed result per item. Separate failures, missing proof and waits. End your final reply with an "Outcome:" block: a 1–2 sentence outcome for Home, then one line per Done when item with its proof (check and observed result).
```

Both keep `Goal: Fix the Juniper queue for empty keys`, the constraints
`No remote writes` and `Preserve empty files`, `Depends on: restore-R-147`,
the user's quote `Never publish the result.` and `Done when: Reproduce, then
pass QueueTests.testEmptyKey`. The generated headers of incidents and
specialist-specific reporting instructions are not rewritten.

## Checkpoints in long turns

A turn sends its whole context again with every model call. A project or child
tab's turn that runs for hours makes hundreds of calls, each carrying everything
the turn has read so far, and the tab's next turn inherits that context. On the
day this was measured, five such turns used 41% of the day's input tokens.

When a turn has run at least 25 tool calls and its context is at
180,000 tokens or more, Cantrip asks the agent at its next tool step to write a
checkpoint and end the turn:

````
```cantrip-checkpoint
Goal: …
State: …
Open waits: …
Next steps: …
Evidence: …
Workspace: …
Unresolved: …
```
````

The first four parts are required. Cantrip then starts a new backend session in
the same run and sends it the checkpoint, the original request, and what Cantrip
itself knows about the tab: its folder and git branch, registered waits, leases,
child tabs, queued messages and any notes you sent mid-turn. The reply bubble,
the queue, the waits and the Done-when check carry on as one turn, and the
transcript shows a "Checkpoint N: continued in a fresh context" step.

The same request is also made at 150 tool calls, 40M input tokens or 60 minutes
in one segment, but only while the context is at least 100,000 tokens: below
that a new session saves nothing. Count and time alone are not the trigger
because Claude Code compacts its own context near its limit, so on the measured
day those three limits alone would have saved about 4% of input tokens against
about 20% for the context ceiling.

What decides the cost of a long turn, measured on three recorded ones (15 hours,
5 hours and 94 minutes; 428M, 70M and 43M input tokens):

- **When the cut comes.** Their contexts passed 180,000 tokens after 20 to 26
  tool calls. While the minimum was 40 calls, every segment ran on to 234,000
  tokens or more. `Specs/turn-events/long-turns.json` holds those turns as
  numbers, and both hosts replay them: with a minimum of 25 the same calls cost
  11%, 13% and 15% fewer tokens, extra checkpoints included.
- **What the new session starts with.** The checkpoint goes out again with every
  later step. The request for it asks for about 8,000 characters and for the path
  or commit of anything already written down, not a copy. A longer checkpoint is
  still carried whole. Two recorded project segments answered with 9,369 and
  8,322 characters where they had written 36,921 and 41,351, in 53 and 34 seconds
  instead of 140 and 138. Fresh sessions given the short ones named the same open
  waits, limits and next work.
- **Earlier turns.** Only the tab's last turn goes with a continued run. The
  checkpoint carries whatever else the run needs from before it.

Cutting off long tool output was measured too and left alone: if three in ten
shortened results are looked up again, a limit of 8,000 characters costs more
tokens than it saves.

A checkpoint is never taken:

- in the middle of a tool call (the request is read after the running step's
  result);
- while the tab holds a resource lease or a simulator, or the backend has
  background work running (the request is put off and made again 20 tool calls
  later);
- without a complete checkpoint: an incomplete one is asked for once more in
  the same session, and if it is still incomplete the run keeps its context and
  checkpoints are off for the rest of that run;
- from a checkpoint the agent wrote and then worked past: only one written
  after the turn's last step is used;
- in Cantrip Home, Familiar, specialist agents, private tabs or council runs.

If the agent finishes the task instead of writing a checkpoint, the turn simply
ends. If the host stops right after a checkpoint, Continue carries the last
checkpoint into the resumed run.

Settings › Home & tabs › Tabs has **Checkpoint long turns** and the context
size that triggers one (40,000 to 900,000 tokens). `defaults write` keys
`contextCheckpointMinToolCalls`, `contextCheckpointToolCalls`,
`contextCheckpointInputTokens`, `contextCheckpointWallMinutes` and
`contextCheckpointFloorTokens` set the rest.

### Every backend, one contract

Each backend reports its turn as the same normalized events (tool started and
ended, one model call with its context, reply text, safe point, session reset),
defined once in `Specs/turn-events/turn-events.v1.json`. The macOS engine
(`ContextCheckpoint.swift`) and the Windows engine (`checkpointEngine.ts`) read
only those events and replay the same 23 recorded fixtures with the same
decisions; `make check` fails if either host's types or defaults drift from the
contract. Each backend declares how a request reaches its agent, where context
sizes come from and whether its session can be replaced
(`Specs/turn-events/capabilities.v1.json`, each supported row naming the test
that proves it):

| Backend (macOS) | Request mid-turn | Context per call | Reset |
|---|---|---|---|
| Claude Code | native | native | native |
| Copilot | native (immediate message) | native (`assistant.usage`) | native |
| Codex | native (`turn/steer`) | native (`thread/tokenUsage/updated`) | native (new thread) |
| Antigravity | fallback: next MCP tool result through Cantrip's relay | native (planner steps) | native |
| ACP | fallback: next terminal output Cantrip returns | fallback: estimated from the transcript, marked `estimated` | native (`session/new`) |

On a fallback the request waits until the agent next calls a tool through
Cantrip; a turn that never does keeps its context. On the Windows host, Claude
Code and Codex checkpoint natively; Copilot and Antigravity keep one context
(see BACKEND-ONBOARDING.md's known gaps).

`cantrip telemetry turns --json` keeps one row per turn. `profile.checkpoints`
is the number taken (absent for exempt turns) and `profile.segments` lists each
segment's `index`, `toolCalls`, `modelCalls`, `inputTokens`,
`firstContextTokens`, `peakContextTokens`, `wallMS` and, when a checkpoint ended
it, `endedBy` (`context`, `toolCalls`, `inputTokens` or `wallTime`), and
`estimated: true` when a context size in it was estimated rather than reported.

Only Claude Code tabs are checkpointed; see the known gaps in
[BACKEND-ONBOARDING.md](../BACKEND-ONBOARDING.md). One real Claude Code turn has
been checkpointed in an opt-in test (`CANTRIP_CHECKPOINT_LIVE=1 swift test
--filter ContextCheckpointLiveXCTests`: 12 file reads, a checkpoint after the
sixth, the new session starting at 29K tokens instead of 77K). Hours-long tasks
on an installed host have not been measured yet.

## Reading the metrics

`cantrip telemetry --days N` adds up only turns whose own cost was recorded and
says how many that is ("Cost: $4.00 for 3 of 5 turns"); the next line has each
day's cost. Turns on Claude Code recorded before the fix of 22 December 2026 hold their session's
running total instead and count as unknown. Rows are kept for 9 days, so the
default 7-day window is whole.

`cantrip telemetry prompts --days 7 [--json]` groups like-for-like requests;
`cantrip telemetry turns --days 7 --json` includes the choice and reason,
numeric `profile.prompt.dispatches` and `profile.prompt.calls`. A call's
zero-based `dispatchIndex` points to its composition, not a claim that the
entire message was billed anew on each model call. Details are bounded at
12 dispatches and 64 calls; omissions are counted. Turn-level usage totals
remain independent of that cap.

Groups separate tab kinds and Home options (`off`, `reuse`, `context`, `tools`
or a combination). Older rows without an options snapshot are **unknown**, not
`off`. The JSON comparison includes wall time, estimated added tokens and
observed repeated reads as p50/p95 with sample counts. Mixed-option dispatches
do not contribute to an arm. These are observational cohorts, not matched trials.

In the turns JSON, `profile.prompt.dispatches[].homeOptions` records the three
switches at dispatch on unrestricted Mac Home turns. `homeStyleChanged` and
`homeRepeatedCharactersSaved` describe the assembled Copilot or Claude Code request;
a fresh runtime may still require the expanded copy. Claude Code also gets the whole
message back when it compacts the conversation during the turn. `selectedHomeContext` records an
actual slice, not just an enabled switch. `profile.prompt.statusPreviewBytesSaved`
counts the size difference in transformed direct MCP response envelopes for
the same Home run, before any recovery reads. It excludes native CLI tools,
local shell previews and billing overhead. Missing fields are not evidence of
zero usage. No tool arguments, results or run IDs are added to those fields.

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
* **Input and cached:** input always includes the cached part. Claude Code and
  Antigravity report the two side by side, so the host adds them. Until
  2026-12-22 Antigravity's were not added: a turn recorded before that may show
  more cached than input, also on another backend if Antigravity was tried first.
* **Cost:** Claude Code reports a running total for its session; the host records
  the difference each turn made, or no cost when the starting total isn't known.
  Turn records carry `costBasis: "turn"`. Claude rows without it (and rows of runs
  that fell back) hold the running total; they are kept as they were and left out
  of cost totals, as is the old `cost` in the daily usage store (now `turnCost`).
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

## Matched correctness replay

**Smart tier routing** is a separate opt-in. Only whole, low-risk lookups
such as “List open tabs” or “What time is it?” can switch to Fast. A short
status, a lint repair or an automatic gate fix is not a lookup. Status,
investigation, history, comparison and ambiguous follow-ups prefer
`gpt-6.3-astra` on Copilot when offered and not blocked. The router respects
explicit tab model picks, edited tier orders, private/local sessions, and
the existing backup chain. Without eligible Astra it keeps the original
selection, not an inferred Fast substitute. Execution rates and prices do
not rank factual answers. Run `Scripts/cantrip-verify run macos-coding-evals-and-routing`
and `CANTRIP_TAB_TEST_ONLY=prompt-efficiency make -j 3 test-session-tabs`.

Run `python3 -B Scripts/prompt-efficiency.py --correctness` with the full Git
history. It compiles the same XCTest fixture against the host at `02aa502d`
(temporary source snapshot under `.build`) and this checkout. Python rejects
missing, duplicate or mismatched pairs and checks the results against separate
expected facts. No inference, live user data, settings changes or routing A/B.
Each split uses 11 tasks twice (cold and simulated warm), not 22 independent
observations. Backend/model, effort (Copilot Astra/high **labels only**),
tool, task and cache state match across revisions; route choice is tested
separately, not credited as a model-quality improvement.

The fixed reader extracts the verified baseline and monitoring deadline with
an unfinished candidate, recalls a decision and reads an omitted worker from
the actual spill. Missing evidence counts as incorrect. A scripted judge
reads scoped replies, including a long log, one retry, one failed check,
one external wait and two unsupported success verdicts. Independently
validated synthetic running-version (development) or reproduction/regression
(held-out) probes are also required for verified acceptance. False completions
count unsupported `met` verdicts **before** the independent probe gate.

| Per split and cache state, 44 pairs total | Control → current |
|---|---:|
| Exact factual answers (including recall) | 2/4 → 4/4 |
| Decision recall | 1/1 → 1/1 |
| False completions | 2 → 0 |
| First-pass verified handoffs | 1/7 → 2/7 |
| Final verified handoffs | 2/7 → 3/7 |

| Split / simulated cache | Estimated uncached input, all tasks | Estimated uncached per verified handoff | Local replay p50/p95 µs |
|---|---:|---:|---:|
| Development / cold | 19,689 → 21,346 | 3,369 → 2,555.7 | 341/6,491 → 662/9,875 |
| Development / warm | 8,761 → 9,106 | 1,517 → 1,054.3 | 109/1,827 → 125/2,153 |
| Holdout / cold | 20,348 → 22,004 | 3,430.5 → 2,597 | 155/2,953 → 153/2,661 |
| Holdout / warm | 9,420 → 9,764 | 1,578.5 → 1,095.7 | 135/2,527 → 174/2,993 |

One local debug run. Counts use rounded-up bytes/4 per component, crediting
only a repeated static protocol or checker prefix in warm cases. Total input
includes the recovery read (854 or 1,395 estimated tokens per split/cache
arm); work-only cost includes **all seven** handoffs, failures, retries,
send-backs and checker inputs, not informational lookups. Total input grew;
cost per verified outcome fell because more work verified. Times include local
construction, parsing and fixture I/O, not compilation, provider or network
latency. Small samples, artificial tasks and a deterministic reader cannot
establish model accuracy, cache hits, actual billing, live acceptance or the
cause of earlier incidents. Keep live comparisons separate and approval-gated.

## Home input experiments

Three independent host defaults, all **off** when absent. They do not select
models or effort levels, grant tools, modify provider histories, or enable
Smart Tier Routing. Validate independently before enabling them on a host.

| Key | What changes on eligible requests |
|---|---|
| `homeTransitionReuse` | A strategy change no longer clears every attended Copilot section. Only the same rendered bytes in the continuing conversation can be referenced. Changed memory catalogs still refresh. The host retains the expanded prompt for a fresh runtime, including a resume where old envelopes may have been stripped. |
| `selectiveHomeContext` | Selects optional Home rows before assembly, using current terms, a clear follow-up's preceding user question, project titles/folders, task matches and existing intent schemas. Matched workspace records, agents, shared rules, required schemas and core memory are not clipped. Selected lists are explicitly partial and never emit removal deltas. The Privacy Gate still sees the original catalog and its ordinary FTS budget. |
| `reduceModelToolResults` | Projects routine rows from supported single-text JSON status replies on direct Home MCP calls. Separately, the unrestricted local OpenAI-compatible tool loop summarizes compiler/test progress, ranks search lines, keeps exit status and hook diagnostics, and folds byte-identical successful reads only in the already-fitted outgoing request. A read still executes every time. |

The selector's soft ceilings (characters / 4) are 500 for short follow-ups,
1,000 for status, 2,000 for investigations and 4,000 for history. These
exclude fixed instructions and core memory. Required data, active approvals,
privacy checks and complete evidence take precedence. Ambiguous, exact-recall,
mutating and attached requests can send the full baseline. A sharp context
drop, provider compaction notice, session or route change, cancellation,
failure, privacy change or periodic refresh invalidates repeated content.

Tool scope matters. The direct relay handles only `crazygame_status` and
`homelab_ops_status` on `homelab`, not arbitrary tools or the intermediate
values consumed by Code Mode, Views or other in-process callers. Errors,
structured MCP results and unknown shapes are not summarized as successes.
Previews carry a full-result reference under `~/.cache/Cantrip/tmp/tool-outputs`
(disposable, directory 0700, file 0600). Retrieve the file via the existing
permitted read tools before relying on omitted detail. Preserve verified
baseline and monitoring evidence; a wait deadline is not a job ETA. On stale,
partial or conflicting evidence, refresh the primary source or owning tab,
match revision, time and conditions, and report unresolved facts as unknown.
If a spill expired, get a fresh result. No new private-mode or sandbox spill path is enabled. Source
capture limits still apply. Diagnostics can exceed a preview target; raw or
authority-sensitive requests keep their original evidence. No claim is made
about native CLI shell output, code-mode intermediate data, or an existing
provider's cached history.

### Reproduction and interpretation

Run `python3 -B Scripts/prompt-efficiency.py --home` in the checkout. It uses
the Swift prompt replay test infrastructure and a temporary SQLite/FTS5 store,
not user sessions, provider APIs, or frozen coding benchmarks. Each of four
synthetic subjects has a follow-up, status, investigation, history, exact recall
and action case. The renderer, FTS retrieval, dispatch builder and final status
reply transformer are production code. Each case starts without dedupe credit;
the four arms rotate order. Twelve cases have status results, with deliberately
repetitive healthy rows. One requires recovering a specific omitted row: the
entire 58,416-byte result is charged in both preview arms. Recovery is a
deterministic fixture read, not an observed model retry. No inferred system
prefix, retained provider history, transport framing or schema cost is counted.

| Arm (24 cases each) | Prompt bytes | Tool bytes incl. recovery | Total bytes | Reduction | Estimated tokens |
|---|---:|---:|---:|---:|---:|
| Original | 197,067 | 362,964 | 560,031 | — | 139,031 |
| Context only | 88,859 | 362,964 | 451,823 | 19.32% | 112,584 |
| Tools only | 197,067 | 68,601 | 265,668 | 52.56% | 65,441 |
| Combined | 88,859 | 68,601 | 157,460 | 71.88% | 38,994 |

Example run; temporary paths and locale-dependent strings can vary. Each
arm passed 24/24 evidence checks, including 20/20 memory checks, and rejected
60/60 damaged controls (wrong approval, false confirmation or incorrect
worker status). These are not model answers or verified task completions.
Separate tests exercise the actual MCP socket, shell failures, ranked search,
read folding and cold-runtime recovery. The isolated style transition fixture
fell from 32,085 to 186 bytes with an unchanged roster. This is not a
prediction of savings for a different roster or an entire conversation.

### Rollout and rollback

Use an isolated Mac test account with this build. From the checkout, choose
one key at a time (substitute the chosen key):

```sh
domain=$(plutil -extract CFBundleIdentifier raw Cantrip.app/Contents/Info.plist) &&
  defaults write "$domain" homeTransitionReuse -bool true
```

Read back each key with `defaults read "$domain" homeTransitionReuse` (substitute
the chosen key). This checks the stored preference, not whether an eligible
request used it. Use the turn fields above for that. Use `-bool false` to roll back on the next
request. Use a fresh **test** conversation between arms so references to
old content cannot contaminate the comparison. Do not restart active sessions.
Try transitions first, then context and tools separately, and only then both.
Measure the same task set with matched backend/model/effort, cold/warm state
and approval policy, and count spill reads and failures too. For a separately
approved live trial compare measured uncached input per verified task, weighted
Home cache reuse, first-token and wall-clock p50/p95, recall, correctness,
false completions and retry rate. Stop on authority, privacy, routing, or
recall regressions. A smaller input alone does not pass the 30–50% uncached
or 95% cache gates.
Use fresh matched sessions, counterbalance order, hold model/effort/tools
and resource limits fixed, and grade actual outcomes independently. Do not
enable a new default on size alone or pool data with the previous benchmarks.
