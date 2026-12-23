# Provider architecture: what to borrow from T3 Code

**Decision, 2026-12-14: keep the Swift Claude Code stream and Codex app-server.**
First measure what happens when someone returns to a long tab. Preserve the
prefix, distinguish process restart from cache expiry, and offer a choice
before spending quota. Do not deploy a speculative summarizer or replace
Claude's transport on the strength of five compactions.

This is a design study, not shipped settings. Source observations below are
for the macOS host at `5b40d78f` and [T3 Code at `49536fcf`][t3], plus the
linked public documentation as of the date above. T3's behavior is not
evidence of provider permission or a latency benchmark. No live inference,
login, credential access, installation or checkpoint changes were needed.

## Priorities

Rank is a recommendation, not measured ROI. Effort is relative: small means
one adapter or probe, medium crosses the host and UI, large changes durable
state, packaging or multiple clients. All targets below are proposed gates.

| Rank | Increment | Expected benefit and measure | Effort / risk |
|---|---|---|---|
| 1 | Cache and resume instrumentation, stable prefixes, explicit return choice | Fewer uncached reads and lower return-to-first-text p95 if prefixes currently change; zero speculative requests | Small to medium / low |
| 2 | CLI-owned quota and sign-in checks; acknowledge live steering | Eliminate direct Claude credential reads for monitoring, false Ready states and ambiguous delivery; prerequisite for unattended work | Medium / medium: version drift |
| 3 | Opt-in pre-expiry preparation on an unchanged Claude fork | Potentially hide a roughly 10 s pause **only** when compaction would block; measure waste, recall and quota too | Large / high: lost context or extra usage |
| 4 | Guided setup, then optional verified Codex installation | Fewer failed first runs and faster recovery from incompatible upgrades; not faster generation | Medium / medium: distribution and updates |
| 5 | Explicit, isolated account instances | Less sign-in churn for people with multiple accounts; zero wrong-account resumes | Large / high: privacy and migration |
| 6 | Claude SDK replacement or shared Codex process pool | No demonstrated speedup; require a material cold-start or reliability win first | Large / high: new failure and approval boundaries |

## What is already there

| Capability | T3 Code | Cantrip today and implication |
|---|---|---|
| Runtime identity | A [registry][registry] distinguishes driver, configured instance, live scope and unavailable instance. Presentation changes need not restart sessions. | [Backend kind and settings](../Sources/Cantrip/Settings.swift#L306) plus [per-tab adapters](../Sources/Cantrip/ChatSession.swift#L498). Keep `BackendKind`; add identity below it, not another router. |
| Claude | [SDK query adapter][claude-adapter] drives a CLI, translates events and keeps a live query. | [Persistent stream-json](../Sources/Cantrip/Backends/ClaudeCodeBackend.swift#L124), not a shell invocation per prompt. Detailed comparison below. |
| Codex | [One app-server per instance][codex-adapter] multiplexes threads. [Native async option][codex-async] and [manual compact][codex-compact] are distinct. | [Per-tab app-server](../Sources/Cantrip/Backends/CodexBackend.swift#L225), `thread/resume` by folder, `turn/steer` with expected turn ID, interrupt, approvals and [last-call usage](../Sources/Cantrip/Backends/CodexBackend.swift#L496). Keep isolation of tab environment, tools and failures. Measure launch time and resident memory before considering pooling. |
| Other runtimes | [Provider packages][packages] include ACP; [Antigravity][agy] has a dedicated adapter. | [Native Copilot SDK](../Sources/Cantrip/Backends/CopilotSessionBridge.swift#L327) already enables background compaction at [40% for Home, Familiar and specialists](../Sources/Cantrip/Backends/CopilotBackend.swift#L319); other tabs use the runtime default. [ACP](../Sources/Cantrip/Backends/ACPBackend.swift#L650) checks load support and profile; [Antigravity](../Sources/Cantrip/Backends/AntigravityBackend.swift#L489) ties resume to the folder. Don't add a second compactor or invent a TTL for these routes. |
| Continuity | Claude can fork; T3 [limits switches by config directory][t3-claude]. Codex can use isolated homes or [share history through a shadow home][t3-codex]. | [Tab keys](../Sources/Cantrip/TabDefaults.swift#L7), native IDs, [missed-turn replay](../Sources/Cantrip/Backends/ClaudeCodeBackend.swift#L155), [transcript and journal](../Sources/Cantrip/Session/ChatSessionPersistence.swift#L80) are different state. Changing an ID alone does **not** prevent replay to a new account. |
| Limits and recovery | [Per-instance snapshots][t3-usage], [Codex probes][t3-codex-driver] and [reset-based recovery][reset] with a run identity. | [UsageTracker](../Sources/Cantrip/UsageTracker.swift#L40) refreshes Copilot, Claude, Antigravity and Codex. [Scoped limits and outages](../Sources/Cantrip/BackendLimits.swift#L293) feed [same-tier alternatives then ordered eligible backups](../Sources/Cantrip/Session/ChatSessionRecoveryAndActions.swift#L329). Preserve privacy gates, exclusions, attempt reporting and Continue on exhaustion. Don't substitute a wait loop, silent retry or another account. |
| Installation | [Vendor installer for Claude, managed or vendor Codex][install]; [versioned Codex assets, checksums and active pointer][managed]. | [Discovery and instructions](../Sources/Cantrip/Onboarding/MacOnboardingModel.swift#L289), configured paths, [status, sign-in and probes](../Sources/Cantrip/BackendStatus.swift#L36), [busy-aware updater](../Sources/Cantrip/BackendUpdater.swift#L161) and [post-update checks with conditional restore](../Sources/Cantrip/BackendUpdater.swift#L219) already exist. Copilot manages its own versions; not every install can roll back. |

## Cache-aware compaction first

**Baseline supplied for the improved Claude V2 follow-up:** 9.925 s median
compaction (five observations), 20.863 s median wall time, 2.492 s median
first token and 30,061 reported tokens per verified result. The [matched
design](../Scripts/coding-pilot/v2/claude/README.md) uses 25 attempts per arm,
synthetic tasks and a scripted `/compact` between prompts. [First token](../Scripts/coding-pilot/v2/claude/matched.py#L222)
is from the **first** turn, not the return; it can be thinking or text.
[Reported tokens](../Scripts/coding-pilot/v2/analysis.py#L31) include cached
input once and output, not subscription charges or uncached input. These
medians cannot be subtracted. Neither the frequency of real cold returns
nor a population speedup is known.

The separate [prompt-efficiency holdout](prompt-efficiency.md) reduced
**estimated assembled input** by 21.86% for Claude and 12.64% for Codex.
That was an offline rendering comparison, not a cache, billing or latency
measurement. Keep its selector fixed within each comparison.

**Three different clocks.** A live process, a resumable transcript and a
warm provider prefix are independent. [Claude idle release](../Sources/Cantrip/Backends/ClaudeCodeBackend.swift#L441)
uses a [30-minute default](../Sources/Cantrip/Settings.swift#L1454). A one-hour
cache can outlive the process; a five-minute cache can expire while it runs.
Extending process lifetime for every tab buys neither cache retention nor
free resumption.

| Evidence | Policy to experiment with |
|---|---|
| [Claude Code caching][cache] normally requests one hour for the main conversation within included subscription usage, five minutes for API/cloud and when drawing on usage credits. Overrides, gateways and helper calls differ. | Infer a **candidate** expiry only from an unambiguous latest root `usage.cache_creation` split (`ephemeral_1h_input_tokens` or `ephemeral_5m_input_tokens`) and a conservative request-start timestamp. Do not infer from plan, response end, total turn input, or a child. Mixed, missing, zero-write/cache-read-only or untimeable samples mean unknown, not an inherited deadline. |
| [T3 computes expiry][expiry], [checks eligibility][idle] at [200,000 tokens][size] and opens a two-minute lead window. [Return prompt, before-expiry beta and Never][t3-claude]; [scheduled tasks][scheduled] can compact immediately if their next same-thread run misses expiry. | Evaluate eligibility without sending. Use current context, not cumulative tokens or model capacity. A 200K model may auto-compact before qualifying. Measure smaller windows separately. Never start after sleep past expiry. A known scheduled return is a stronger signal than an abandoned tab, not consent to spend. |
| [Claude native idle and precompute settings][settings] cover specified interactive/background surfaces, not a promise for `-p`. [T3 starts at 65%][background] of the distance from retained context to the compact threshold, [forks and compacts][fork], then [reconstructs the tail from undocumented transcripts][tail]. | Verify version and native ownership first. Never double-summarize, override a disabled setting or splice vendor logs. Prefer a supported native path. Otherwise accept an unchanged fork only; skip if ownership, isolation or cleanup cannot be established. |
| [OpenAI API retention][openai-cache] varies by model and mode, from short inactivity windows to extended retention. It is **not** a Codex subscription deadline. | Observe `cachedInputTokens` against idle time. [App-server][app-server] `thread/compact/start` returns immediately; measure `contextCompaction` item and terminal turn, not the acknowledgment. Test [documented post-turn thresholds][codex-config] only on compatible versions, separately from T3's async flag. No expiry timer. |

**Prefix experiment.** Keep invariant system guidance, project rules and
approved tool definitions deterministic; append volatile context and
current requests last where the protocol allows. Never postpone a policy,
file, tool or model change to preserve a hit. Compare equivalent launches
using in-memory equality and reason codes, not exported content or hashes.
Claude's summary request can reuse a warm prefix, but it still generates
output and the next turn rebuilds project and conversation context. After
expiry `/compact` can pay for a full reread **and** that rebuild. Default
to **Keep history**, with **Compact once** and **Never suggest**; explain
the trade-off, not a guaranteed saving. No keep-alive requests.

### Bounded offline evidence

* Replayed invented frames through [V2 `Events.update`](../Scripts/coding-pilot/v2/claude/client.py#L115).
  A success missing usage raised `missing-usage` normally; after
  `system/compact_boundary` it returned `compacted=true`, input/cache/output
  `0/0/0`. With 100 input, 200 written, 1,000 read and 50 output it returned
  `1300/1000/50`. This proves **missing can look free**, not that any
  particular checkpoint row was missing. Do not revise historical scores.
* A synthetic clock sweep used TTL evidence {neither, 5m, 1h, both}, age in
  seconds {179, 180, 299, 300, 3479, 3480, 3599, 3600}, busy and changed
  booleans and context {199999, 200000}. Requiring one TTL, age in
  `[TTL-120, TTL)`, idle, unchanged and at least 200K admitted **4/256**,
  including two with only one second left. This checks the proposed rule,
  not traffic prevalence. Also require time left greater than p95 resume
  plus dispatch and a safety margin; skip when unknown.
* **Sensitivity, not a forecast:** let `q` be the fraction of preparations
  that actually replace a blocking compact. For 100 preparations at 50%,
  90% and 95% use, respectively 50, 10 and 5 are wasted: **100%, 11.1%,
  5.3%** more summaries than on demand (`1/q - 1`). A 10% count overhead
  budget requires at least 90.91% useful. Even at 100%, assuming all five
  V2 events were eligible and each took exactly 9.925 s, hiding them would
  average **1.985 s per attempt** in that mix, before restart and cache
  rebuild. A return that would simply keep history saves no blocking compact.
  Count actual input, writes, reads, output and quota separately; equal
  request counts do not mean equal cost.

## Claude CLI versus Agent SDK

The [official SDK overview][sdk] describes a Python/TypeScript library that
runs the Claude Code binary, and explicitly documents subprocess use for
other languages. [The TypeScript interface][sdk-ts] adds useful controls;
it does not remove the CLI or model latency.

| Capability | Swift today | SDK difference and decision |
|---|---|---|
| Startup and streaming | [Launch](../Sources/Cantrip/Backends/ClaudeCodeBackend.swift#L906) on demand; reuse by launch signature. [Partial text, thinking and tool events](../Sources/Cantrip/Backends/ClaudeCodeBackend.swift#L1187). | `query` and `includePartialMessages` provide typed frames. `startup()` can overlap initialization; alpha `prewarm()` has restrictions including no resume. Compare with early initialization of the same CLI **only** after workspace trust and configuration are resolved. Measure cold, resumed and warm separately, including RSS and hooks. |
| Interception and permissions | [PreToolUse and post-edit hooks](../Sources/Cantrip/Backends/ClaudeCodeBackend.swift#L1087), [stdio questions and approvals](../Sources/Cantrip/Backends/ClaudeCodeBackend.swift#L1149), sandbox, Home/child policy and read-only seats. | SDK hooks plus `canUseTool`; [the callback only sees prompts left after earlier decisions][permissions]. It cannot replace the pre-tool gate. Preserve deny/ask, cancellation, per-send confirmation and read-only behavior in every mode. |
| Steering and stop | [Injection](../Sources/Cantrip/Backends/ClaudeCodeBackend.swift#L222) returns true when a write is queued, not when Claude consumes it; each message carries a `uuid`, and the CLI's `command_lifecycle` events say when it was taken in (`SteeringReceipts`). In-band `interrupt` preserves the session when safe; `stop_task` targets an agent. | Streaming input, interrupt receipts on capable versions and `backgroundTasks()` help. [T3 tracks pending steers][steer] and can background long work. First try [CLI acknowledgments][cli] with stable message IDs. An echo is not proof of execution. Requeue once only on definite non-delivery; surface uncertainty instead of replaying side effects. Never silently background a command. |
| Resume and maintenance | `--resume`, seen-turn cursor, background wakes, idle cleanup and policy integration already work through Swift. | Typed resume/fork and lifecycle helpers reduce hand-parsing, but add a bridge runtime, dependency/version coordination, event translation and crash recovery. The [CLI also supports forks][cli]. No evidence that a rewrite improves steady-state time. |

**Billing is not authorization.** [Anthropic's October update][billing]
says plan-authenticated Agent SDK and `claude -p` use subscription limits;
the proposed June change was paused. Linked Console API credits are a
different path, and [usage credits][credits] can incur charges. The
[Claude Code product conditions][legal] require commercial terms for
offering/running it in products unless otherwise agreed, an unmodified
binary, all native sign-in methods intact and direct end-user billing.
Users may sign into that binary themselves. Developers must not collect or
intermediate credentials, offer their own Claude.ai login or proxy consumer
plans. [SDK guidance][sdk] requires prior approval to offer Claude.ai login
or rate limits; developer integrations should use Console or supported cloud
auth. Don't promise subscription eligibility for a Cantrip SDK product.
Confirm terms for the deployment before expanding it; no conversion to API
or paid overage.

[OpenAI distinguishes][openai-auth] ChatGPT plan use from API billing.
[App-server auth][app-server] remains available for existing local or
open-source apps, **not commercial or hosted services**. Retain CLI-owned
browser/device login for eligible local use. Treat [Sign in with ChatGPT][siwc]
for products as a separate approval and entitlement project, not a token
bridge or a drop-in substitute for Codex limits.

## Phased rollout and stop conditions

All experiments are independent, off by default and reversible. Only the
offline checks above and below ran. Any inference needs separate approval,
a fixed call budget, confirmed included usage with paid paths disabled and
no fallback during the experiment. Ordinary user turns retain existing routing.

**0. Observe without sending.** The Swift adapter currently folds cache
writes into input without retaining their TTL, and [system events](../Sources/Cantrip/Backends/ClaudeCodeBackend.swift#L1373)
don't record a compact boundary in the profiler. Extend [the existing per-call fields](../Sources/Cantrip/Backends/Backend.swift#L458),
[Claude root usage](../Sources/Cantrip/Backends/ClaudeCodeBackend.swift#L873),
[turn profiler](../Sources/Cantrip/HarnessTurnProfile.swift#L149) and
[prompt comparison](../Sources/Cantrip/PromptEfficiency.swift#L122), not a
second collector. Add optional TTL/write bins, idle age, process state,
spawn-to-ready, resume-to-dispatch, compact start/boundary/end, first
visible text and prepare/use/discard reason. Time only observed intervals.
Keep `telemetry prompts`/`turns`, caps, omissions, private exclusions and
[adaptive profile](prompt-efficiency.md) unchanged. Use the existing
single-route comparison groups; keep failures and unused preparations
in the experiment cost numerator even if nobody returns. Record each
preparation once, never as a verified turn. Export only bins, durations,
counts and reason codes, not IDs, paths, content or account details.
Missing counters stay unknown. **Gate:** legacy records decode; synthetic
duplicate, child, partial, missing and mixed-route frames never create a
false expiry or double charge. No new provider calls or content retained.
Rollback: disable collection; old readers ignore optional fields.

**1. Stabilize prefixes and fix readiness before automating.** Record when
a preparation would have run, then separately test stable ordering and the
return choice. [Onboarding](../Sources/Cantrip/Onboarding/MacOnboardingModel.swift#L316)
currently maps an installed path with unknown cached status to Ready.
Show *Installed, checking* until a bounded probe confirms it. Use
`claude auth status`, stream [limit events](../Sources/Cantrip/Backends/ClaudeCodeBackend.swift#L562)
and Codex `account/read` without refresh plus [rate-limit reads/updates](../Sources/Cantrip/CodexUsage.swift#L98).
The [default Claude loader](../Sources/Cantrip/UsageTracker.swift#L216)
currently [reads a login credential for direct quota polling](../Sources/Cantrip/ClaudeUsage.swift#L59).
Retire that dependency before expanding account support. [V2 preflight](../Scripts/coding-pilot/v2/claude/client.py#L37)
already uses a CLI `get_usage` control; treat this as version-dependent,
not a guaranteed public API. Validate against fixtures, use only where
supported, otherwise show stale/unknown and preserve live rejections.
The existing V2 validator accepted one invented healthy Max record and
blocked seven variants: missing weekly, 95% short or scoped, absent overage
state, payable credits, enabled spend and locked window. That's parser
evidence, not proof of anyone's entitlement.

**Gate:** no direct credential reads in the new path, no false Ready
states, no lost or duplicate deliveries in timeout/stop/restart fixtures,
unchanged fallback order and policy decisions. For ordering, target at least 10%
lower uncached input per verified result with no recall loss. Rollback:
disable ordering and hints independently; fall back to event-only monitoring,
never credential access.

**2. Trial preparation, not automatic history replacement.** Follow at
least 100 eligible idle episodes for 24 hours each without sending.
Count no-return, kept-history, invalidation and native compact separately.
If fewer than 91% would have needed a still-valid summary, reject that
timing rule before spending quota. Test an explicit **Prepare once** on
a supported same-account fork before any timed arm. Limit timed trials to
confirmed one-hour,
large, likely-to-return Claude sessions. One job per idle generation,
one per host, no retries. Require fresh headroom in every relevant window
and no paid path. Skip for native precomputation, private/restricted routes,
pending approvals, queued sends, active tools, background wakes, merges,
updates or recovery. Preparation cannot use tools or edit the workspace.
If that guarantee conflicts with prefix reuse, remain observation-only.

Capture tab revision, native session/head, instance and account generation,
model/effort, working tree including uncommitted edits, rules, permissions
and tool configuration. Recheck before launch and atomically before use.
Foreground input wins: cancel or discard on mutation, stop, external edit,
expiry of the prepared result, ambiguous completion or restart. Never join
an edited tail, advance `.seenTurns` for maintenance, or wait on unfinished
work. Adopt only after a confirmed compact boundary and successful result
on the fork, at the user's next send, with **Keep history** still available.
Until then the original transcript and session binding remain authoritative.
After new turns, never roll back to an old cursor and silently lose them.

**Gate:** separately approved, counterbalanced matched sessions, fixed
model, effort, version, tools, prompt profile and task; compare Keep,
on-demand and prepared on the same workload. Separate warm-process,
restarted-warm-cache and cold returns. Use at least 30 matched returns per
arm for a pilot, not a p95 claim. Require repeatable p95 return-to-visible-text
improvement of at least 20% and 1 s, no worse verified completion/recall
or false-Done rate, no more than 5% extra uncached input or reported total
tokens per verified result and at most 10% extra summaries versus on-demand.
Compare against Keep separately; include failures and waste, and report
window utilization separately. Before expanding, require at least 200
matched returns per arm and a paired 95% interval for the p95 improvement
excluding zero, resampling whole tasks. Missing cost coverage, paid
exposure, stale adoption or approval drift stops the arm.
Rollback: cancel preparations, discard unused forks through supported
operations and resume the authoritative session. No benchmark checkpoint reuse.

**3. Guided install before managed install.** Keep explicit paths, existing
discovery and update preferences. Show the source, version and destination
before a user-approved install. Let `claude auth login` complete in the
vendor flow or `codex login` use the browser or approved device flow;
recheck status without collecting passwords, keys or redirects. Never
enable a disabled sign-in method. For an explicitly selected managed
Codex runtime, pin a tested version per OS/architecture in a trusted manifest;
stage side by side, verify upstream provenance, digest and platform signature
where available, then run bounded version, handshake, model-list, status and
fixture protocol checks without inference. Respect active runs and pending
Home tasks. Switch an app-owned pointer atomically; preserve the last good
version. Keep Claude vendor-managed unless redistribution, [signed manifest
verification and version behavior][setup] are settled. Don't claim a permanent
pin for a self-updater. Never replace PATH binaries or change login settings.
**Gate:** corrupt, incompatible, canceled and interrupted updates leave the
old selection runnable; failed health check restores and re-probes it;
unsupported installs offer manual repair. Track first-run success and time
to ready. Rollback: select last good or the original user path, not a
different account.

**4. Isolated accounts, not rotation.** Start with an implicit default
instance for legacy tabs; require explicit selection for a new account.
Store an opaque ID, local label, backend, executable selection and config
root, not credentials. Use [distinct `CLAUDE_CONFIG_DIR` values][auth]
(not sufficient for keyless Console sign-ins) or [separate `CODEX_HOME`
roots][home]. Verify effective account isolation including OS credential
stores; refuse ambiguous or aliased profiles. No `HOME` replacement,
shared shadow histories, copied auth or account switching at a limit.

Bind launch, login, model discovery, usage/windows, cooldowns, helper calls,
children, scheduled runs, journal recovery, native IDs, replay cursors and
prompt observations to the same instance and identity generation. Show
plan, used percentage, reset and freshness per label; never pool allowances.
Invalidate on external account change; labels alone don't change identity.
Keep rules, memory, MCP grants and histories separated; configuration
directories alone aren't a filesystem sandbox. Remote clients select authorized opaque IDs, never
supply paths or environment. Resume only the exact binding. Switching while
idle starts a clean tab; any handoff needs explicit review of the content
and destination. Existing fallback entries keep their configured order and
authorized targets. Never enumerate sibling accounts as fallback candidates.
**Gate:** two synthetic profiles across restart, logout, quota exhaustion,
folder change and concurrent tabs show zero cross-profile reads, replay,
misattributed usage or implicit switches. Rollback: disable new bindings,
preserve old defaults, pause unmatched tabs rather than remapping them.

**Revisit the SDK only** if a documented capability is essential and
unavailable through the CLI, or a separately authorized side-by-side trial
beats the same latency gate after controlling for prewarming. Require
[backend parity](../BACKEND-ONBOARDING.md), no warm-path or memory regression,
and an approved billing path. Keep the current adapter selectable; never
dual-send a user turn.

[t3]: https://github.com/pingdotgg/t3code/tree/49536fcf43614858f632d9edf536af357cca4e8e
[t3-claude]: https://t3.codes/docs/providers-claude
[t3-codex]: https://t3.codes/docs/providers-codex
[registry]: https://github.com/pingdotgg/t3code/blob/49536fcf43614858f632d9edf536af357cca4e8e/apps/server/src/provider/ProviderInstanceRegistry.ts#L36-L85
[packages]: https://github.com/pingdotgg/t3code/tree/49536fcf43614858f632d9edf536af357cca4e8e/packages
[agy]: https://github.com/pingdotgg/t3code/blob/49536fcf43614858f632d9edf536af357cca4e8e/apps/server/src/orchestration-v2/Adapters/AntigravityAdapter.ts
[claude-adapter]: https://github.com/pingdotgg/t3code/blob/49536fcf43614858f632d9edf536af357cca4e8e/apps/server/src/orchestration-v2/Adapters/ClaudeAdapter.ts#L3053-L3089
[codex-adapter]: https://github.com/pingdotgg/t3code/blob/49536fcf43614858f632d9edf536af357cca4e8e/apps/server/src/orchestration-v2/Adapters/CodexAdapter.ts#L2084-L2090
[codex-async]: https://github.com/pingdotgg/t3code/blob/49536fcf43614858f632d9edf536af357cca4e8e/apps/server/src/orchestration-v2/Adapters/CodexAdapter.ts#L1840-L1845
[codex-compact]: https://github.com/pingdotgg/t3code/blob/49536fcf43614858f632d9edf536af357cca4e8e/apps/server/src/orchestration-v2/Adapters/CodexAdapter.ts#L9721
[t3-usage]: https://github.com/pingdotgg/t3code/blob/49536fcf43614858f632d9edf536af357cca4e8e/apps/server/src/provider/Drivers/ClaudeDriver.ts#L342-L398
[t3-codex-driver]: https://github.com/pingdotgg/t3code/blob/49536fcf43614858f632d9edf536af357cca4e8e/apps/server/src/provider/Drivers/CodexDriver.ts#L238-L360
[reset]: https://github.com/pingdotgg/t3code/blob/49536fcf43614858f632d9edf536af357cca4e8e/apps/server/src/orchestration-v2/usageLimitRecovery.ts#L17-L62
[install]: https://github.com/pingdotgg/t3code/blob/49536fcf43614858f632d9edf536af357cca4e8e/apps/server/src/provider/providerInstallation.ts#L230-L251
[managed]: https://github.com/pingdotgg/t3code/blob/49536fcf43614858f632d9edf536af357cca4e8e/apps/server/src/provider/CodexInstallation.ts#L605-L719
[expiry]: https://github.com/pingdotgg/t3code/blob/49536fcf43614858f632d9edf536af357cca4e8e/apps/server/src/orchestration-v2/Adapters/ClaudeAdapter.ts#L301-L387
[idle]: https://github.com/pingdotgg/t3code/blob/49536fcf43614858f632d9edf536af357cca4e8e/apps/server/src/orchestration-v2/IdleCompaction.ts#L6-L109
[size]: https://github.com/pingdotgg/t3code/blob/49536fcf43614858f632d9edf536af357cca4e8e/packages/shared/src/claudeCompaction.ts#L41-L46
[scheduled]: https://github.com/pingdotgg/t3code/blob/49536fcf43614858f632d9edf536af357cca4e8e/apps/server/src/orchestration-v2/IdleCompactionService.ts#L134-L161
[background]: https://github.com/pingdotgg/t3code/blob/49536fcf43614858f632d9edf536af357cca4e8e/apps/server/src/orchestration-v2/BackgroundCompaction.ts#L16-L136
[fork]: https://github.com/pingdotgg/t3code/blob/49536fcf43614858f632d9edf536af357cca4e8e/apps/server/src/orchestration-v2/Adapters/ClaudeAdapter.ts#L17248-L17365
[tail]: https://github.com/pingdotgg/t3code/blob/49536fcf43614858f632d9edf536af357cca4e8e/apps/server/src/orchestration-v2/Adapters/claudePreparedCompaction.ts#L324-L330
[steer]: https://github.com/pingdotgg/t3code/blob/49536fcf43614858f632d9edf536af357cca4e8e/apps/server/src/orchestration-v2/Adapters/ClaudeAdapter.ts#L6254-L6272
[cache]: https://code.claude.com/docs/en/prompt-caching
[settings]: https://code.claude.com/docs/en/settings-reference#idlecompaction
[sdk]: https://code.claude.com/docs/en/agent-sdk/overview
[sdk-ts]: https://code.claude.com/docs/en/agent-sdk/typescript
[permissions]: https://code.claude.com/docs/en/agent-sdk/permissions
[cli]: https://code.claude.com/docs/en/cli-reference
[legal]: https://code.claude.com/docs/en/legal-and-compliance
[billing]: https://support.claude.com/en/articles/15036540-use-the-claude-agent-sdk-with-your-claude-plan
[credits]: https://support.claude.com/en/articles/12429409-manage-usage-credits-for-paid-claude-plans
[auth]: https://code.claude.com/docs/en/authentication#log-in-with-multiple-accounts
[setup]: https://code.claude.com/docs/en/setup#binary-integrity-and-code-signing
[app-server]: https://developers.openai.com/codex/app-server
[codex-config]: https://developers.openai.com/codex/config-reference
[openai-cache]: https://developers.openai.com/api/docs/guides/prompt-caching
[openai-auth]: https://learn.chatgpt.com/docs/auth
[home]: https://developers.openai.com/codex/config-advanced
[siwc]: https://developers.openai.com/siwc
