# Onboarding a new AI backend

Read this before adding a backend (a new agent CLI, SDK or API) to Cantrip, or before
deepening support for one that only half works. It is written for the coding agent doing the
work as much as for people: follow it in order and finish the checklist at the end.

A backend is "onboarded" only when every Cantrip feature that the backend *can* support works
through it, on every surface, and the features it can't support fail clearly. Launching the
CLI and streaming text is the start, not the finish.

The guide collects what four onboardings taught. Each lesson names the commit that fixed it,
so `git show <sha>` gives the details.

- **Copilot** came first, so most features were built for it. Its lessons are mostly about
  the CLI's runtime: version changes, crashes, sign-ins and memory.
- **Claude Code** worked for months while silently missing those features: background agents,
  per-tab models, earlier turns, MCP servers and Home's protocol. They were added later in
  d1549c6 and bb39eeb.
- **Antigravity** (`agy`) first shipped streaming and tool checks (84827f8), and then needed
  about a dozen fixes to reach parity.
- **Codex** first ran one `codex exec` per turn, which couldn't check tools, resume or report
  limits. Moving to `codex app-server` (933def2) gave it all three.

The lesson common to all of them: **a feature built for one backend doesn't reach the others
unless someone checks.** Section 5 is that check.

User-facing setup for existing backends is in [docs/backends.md](docs/backends.md).
For the T3 Code comparison, subscription boundaries and proposed experiments,
see the [provider architecture study](docs/provider-architecture.md).

## 1. Investigate the CLI before writing code

Install the CLI, sign in, and answer each question from its `--help`, docs and real output.
Save sample output (JSON lines, errors) as test fixtures. Write down the CLI version you
tested: Copilot 1.0.88 changed when a turn counts as idle and when background agents start,
which broke queued messages and subagent cards until Cantrip caught up (a8df390, edd4aba).

| Question | Why Cantrip needs it | Claude Code | Copilot | Antigravity | Codex (0.166.0) |
|---|---|---|---|---|---|
| Is there a headless, structured stream? | Text, reasoning, tool steps and errors must come from fields, not scraped terminal text. | `-p --input-format stream-json` plus a control protocol | SDK session through a Node bridge (`CopilotSessionBridge`); ACP for Copilot Remote | `--input-format`/`--output-format stream-json` | `codex app-server --listen stdio://`: JSON-RPC 2.0 items, deltas and server requests |
| One process for many turns, or one per turn? | Process lifecycle, idle cleanup, mid-turn input. | Persistent per tab | Persistent runtime per tab (0.5 to 3 GB) | Persistent per tab | Persistent app server per tab |
| How do you resume, and is it tied to a folder? | Tabs survive restarts and folder changes. | `--resume <id>` | `resumeSession(id)` | `--conversation <id>`; tied to the starting folder | `thread/resume` (`excludeTurns`); a thread keeps its folder, so Cantrip starts a new one when the folder changes |
| How do you stop a turn and keep the session? | Stop must keep the conversation. | `control_request` `interrupt` on stdin | `session.abort()` | `SIGINT` | `turn/interrupt` |
| Can a running turn take new messages? | Live steering and "send now". | Yes | Yes | No | Yes, `turn/steer` with `expectedTurnId` |
| How are models listed, without spending quota? | Pickers must show the account's real catalog. | `initialize` reply | Account models API, with efforts and context tiers | `agy models` | `model/list` (efforts, default effort, default model) |
| Which effort, reasoning or context options exist? | Per-tab and Home task model settings. | Effort | Reasoning effort, context tiers (from `--help` and the API) | `--effort low/medium/high` | Per-model efforts (`low` to `max`, `ultra` on some) |
| How are usage limits reported, on error and on demand? | Usage limit fallback and the Usage Limits screens. | `rate_limit`/`billing_error` errors and a `rejected` rate-limit event with reset time; usage API | `session.error` `errorType`/`errorCode`; GitHub allowance endpoint | No error code: the error reads "Individual quota reached. … Resets in 4h44m53s.", matched by wording with the reset parsed from it; `agy -p /usage` | `error` with `codexErrorInfo` `usageLimitExceeded`/`rateLimitExceeded`; `account/rateLimits/read` and `account/rateLimits/updated` with `resetsAt` |
| Can every tool call be checked before it runs? | Action policy, read-only council seats, Home guardrails. | `PreToolUse` hook and `--permission-prompt-tool stdio` | SDK `onPermissionRequest` | Global `PreToolUse` hook | Under `approvalPolicy: untrusted`: `item/commandExecution/requestApproval`, `item/fileChange/requestApproval`, `mcpServer/elicitation/request` (`codex_approval_kind: mcp_tool_call`), `item/permissions/requestApproval` |
| What runs without asking when no permission flags are set? | You must know what escapes the check. | Its permission mode decides | Each tool asks through `onPermissionRequest` | File edits in the workspace | Commands Codex knows are safe reads (`cat`, `ls`) |
| What is the safest native mode, for read-only seats? | Council advisors must not act. | `--permission-mode plan` | A read-only session with no tools | Cantrip's hook only allows reads | `sandbox: read-only` with `untrusted` |
| How are subagents and background work reported, and can one be stopped? | Subagent monitor, `watch-`/`side-` agents. | `task_started`, `background_tasks_changed`, `task_notification`; `stop_task` | `subagent.*` events; `tasks.cancel` | Steps plus transcript files | `collabAgentToolCall` and `subAgentActivity` items; none can be stopped alone |
| Where do MCP servers, skills and slash commands come from? | Slash command discovery, shared MCP servers. | `initialize` reply; its own MCP config | Throwaway SDK session (`commands.list`, `skills.list`); `~/.copilot/mcp-config.json` | Skill folders under `~/.gemini` | `-c mcp_servers.<name>.*` overrides per launch; `skills/list` |
| Where are its sign-ins stored? | Features must run the binary that owns the sign-in. For a sign-in from a paired client, find its device flow, or the option that prints a link and reads a pasted code from a plain pipe (`MonitoredBackend.signInMode`, `PasteCodeSignIn`). | Login keychain | Keychain items of the signed CLI binary | CLI's own store | `~/.codex/auth.json` (`codex login`); Cantrip never reads it |

If a question has no answer, mark the feature unsupported and make sure Cantrip says so
(for example `SubagentCancelError.unsupported`). Don't fake it.

## 2. Map Cantrip's features to the backend

Fill in this table for the new backend before wiring anything. Every row must end up either
working or deliberately unsupported with a clear message.

| Cantrip feature | What the backend must provide | Where Cantrip does it | Reference |
|---|---|---|---|
| Streaming reply | `BackendEvent`s: `.textDelta`, `.thinkingDelta`, `.status`, then one `.turnEnd` with the reason and exactly one `.done` or `.failure` (`BackendEvent.ending`) | `Backends/Backend.swift` | every backend |
| Tool steps | `.activity(ToolActivity)` via `ToolActivityFactory`, with an honest final state | `Backend.swift`, the backend's parser | `ClaudeCodeBackend`, `AntigravityBackend` |
| Token usage and context | `.usage` per turn (convert cumulative totals to deltas), `.context` with the breakdown if reported | backend | b343e18; `AntigravityBackend.handleResult` |
| Conversation resume | Session ID under a per-tab `persistKey`; `reset()` clears it | `TabDefaults.swift`, `ChatSession.backendKeepsSession` | all CLI backends |
| Earlier turns | Replay the turns the backend's own session hasn't seen | backend | bb39eeb |
| Stop | `cancel()`; `interruptTurn()` when the session survives | backend | b74702b |
| Live steering | `injectMidTurn`, `sendNowMidTurn`, `supportsMidTurnInjection`, `canSteerTurns` | backend | 553237b, a8df390 |
| Context checkpoints | `turnCapabilities` (`BackendTurnCapabilities`: `noteDelivery` midTurn/toolResult/none, `contextUsage` reported/estimated, `sessionReset`, `backgroundWork`), declared exactly as the backend's row in `Specs/turn-events/capabilities.v1.json` with a conformance test named as its `proof`; one model call per `.context` with an `invocation` (or a single-call `.usage`); `hasLiveBackgroundWork` when tracked; a `reset()` that is safe right after `.done`. Native-on-every-count adapters may just set `supportsContextCheckpoints`. The engine reads only normalized turn events (`TurnEvents.swift`, contract `Specs/turn-events/turn-events.v1.json`, checked by `make check`) | `TurnEvents.swift`, `ContextCheckpoint.swift`, `Session/ChatSessionContextCheckpoint.swift`; Windows `turnEvents.ts`, `checkpointEngine.ts` | all five macOS backends (`BackendCheckpointConformanceXCTests`); Windows Claude Code and Codex (`tests/checkpoint-host.test.ts`) |
| Agent policy | Every tool call, in every tab, sent to `AgentPolicyGate.decide` before it runs, also under Act on my behalf; denials add a failed step (`AgentPolicyGate.denialActivity`); asks through `.inputRequired`; read-only seats only look | `AgentPolicy.swift`, `AgentPolicyGate.swift`, `AgentPolicySetup.swift` | Claude's `PreToolUse` hook, Copilot's `onPermissionRequest`, Codex `untrusted` approvals, `AntigravityHook.swift` |
| Cantrip Home | `CantripHomeGuardedBackend`, `CantripHomeApproval.chosen(for:)` | `CantripHomeGuardrails.swift` | fd7faaa, d774fe6 |
| Per-tab model and effort | Model catalog, `modelOverride`, `effortOverride` | `ClaudeModels.swift`, `SessionTabMetadata.swift`, `SessionModelSettings*.swift` | c480a60, d1549c6, a1e4a83 |
| Home task models | Model list for task settings | `CantripHomeTaskModels.swift` | 5062f5b |
| Model tiers | Its real models for fast, standard and deep, first choice first, each with an effort; a model scope per quota so a used-up model moves to the tier's next one | `ModelTierMap.defaults` in `ModelTiers.swift`, `BackendLimitTracker.modelScope` | `ModelTierTests.swift` |
| Child tabs | Inherit the parent's model; shared Simulator/build turns enforced in the tool check | `ChildTabCoordinator.swift`, `ChildTabResources.swift` | d1549c6 |
| Council seats | Own session per seat and model; safest native mode | `ChatSession` council setup, `TabDefaults.council*` | 1c1b362, 6dd4ee5 |
| Usage limit fallback | `.usageLimit(UsageLimitReport)` from a structured code, sent just before `.failure`; `scope` when the limit covers only some models; `window` naming the quota, so a usage read that shows room can lift the limit | `BackendLimits.swift`, `ChatSession` | 825fcfb, 86abf76 |
| Usage Limits screens | Quota used and reset times, read without spending quota | `UsageTracker.swift`, `CopilotUsage.swift`, `CopilotUsageView.swift`, `QuotaFetcher.swift` | 5c08fdc, 3a04b3f |
| Auto routing, queue plans, Done-when checks | A tool-free, fast one-shot call | `MessageRouter.swift`, `ChatSession.routerProvider` | daa63fe |
| OpenAI-compatible API | A stateless, tool-free one-shot call with images, structured limit errors and token or premium-request counts | `OneShotCompletion.swift`, `OpenAIEndpoint.swift` | this guide's section 4, "Routing and other helper calls" |
| Memory consolidation (optional) | Same one-shot call, with write limits | `ConsolidationPolicy.swift`, `Consolidator.swift` | 6b2942f, 291336e |
| Slash commands and skills | Built-ins plus discovered skills | `BackendCommands.swift`, `BackendCommandDiscovery.swift`, `BackendCommandCatalog.swift` | 2a2272c |
| Shared skills library | Read skills from `~/.agents/skills` (or a folder Cantrip links into) | `SkillsLibrary.swift` (`targets`) | this guide's "Skills and project rules" |
| Folder rules and repo rules | AGENTS.md read by the CLI; Cantrip's folder rules in the session's system instructions | `FolderInstructions.swift`, backend guidance | this guide's "Skills and project rules" |
| Subagent monitor | `ToolActivity.subagent` (`SubagentInfo`); `canCancel` only if it really can | `SubagentMonitorView.swift`, `RemoteHistory.swift` | c70aaa8, edd4aba, 21b114d |
| Background watchers and parallel requests | `watch-*` and `side-*` background agents, `.backgroundWake`, `supportsParallelSubagents` | backend system guidance | 29f4f46, d1549c6 |
| Long commands | `.heartbeat` while a step runs without output | backend | 751f6eb |
| Idle memory release | Stop an idle process; resume on the next message | backend, `Settings` idle delay | e3ace30 |
| Attachments and screen captures | Files staged where the CLI can read them | backend | `AntigravityBackend.stagePromptAttachments` |
| Shared MCP servers | Pass Cantrip's or Copilot's local MCP servers to the CLI | `ClaudeSharedMCP.swift` | bb39eeb, c9a0739 |
| `cantrip tab ask`/`read` | `CANTRIP_TAB_ID` in the agent's environment (`tabID` set by `ChatSession`) | `TabInsight.swift` | 0b9c00a |
| `sudo`/`ssh` prompts | `RemoteAskpass` broker on the child process | `RemoteAskpass.swift` | 087f1c5 |
| Reply visibility | `ReplyVisibility.guidance` in the session's system message | `Backend.swift` | f3ca958, 05b8c08 |
| Cards | `CardComposer.richCardGuidance(command:)` (the `weather` block and the generic `card` block) in the session's system message and Home's protocol; `cantrip weather` for the card's numbers; tool cards (Kiwi `search-flight`, a tool's `"cantrip/card"`) and checking a `card` block need the tool's result in `ToolActivity.output`; Home runs learn run-result cards from `RunCards.guidance` in the background protocol, and a run's `card` block is checked against its own `ToolActivity.output` | `CardDocuments.swift`, `WeatherCards.swift`; spec in `docs/cards.md` | b353dfc |
| Build and transfer cards | Shell steps with `terminalCommand` (through `ToolActivityFactory`) emitted as `.running` when the command starts and finished with its output; a command moved to a background shell reported with `.commandFinished(FinishedCommand)` when it ends; `ToolActivity.buildStep` (`BuildStep.latest`) and `ToolActivity.transfer` (`TransferProgress.latest`, set only when `TransferProgress.moves`) from streamed command output where the CLI streams it; tools that read a background shell keep its `shellId`/`bash_id` in their input; `outputTail` kept when output is clipped | `BuildCards.swift`, `Backend.swift`; spec in `docs/cards.md` "Build cards" and "Transfer cards" | Copilot `tool.execution_partial_result` and `system.notification` `shell_completed`; Claude `task_notification`; Codex `item/commandExecution/outputDelta` |
| Terminal CLI | `cantrip ask --backend <name>` aliases | `CLIServer.swift`, `HostControl.swift` | 84827f8 |

Codex (0.166.0), as wired in `CodexBackend` and `CodexAppServer`:

| Feature | Codex |
|---|---|
| Streaming reply and tool steps | `item/agentMessage/delta`, `item/reasoning/summaryTextDelta`; `item/started`/`item/completed` for `commandExecution`, `fileChange`, `mcpToolCall`, `webSearch`, `imageGeneration` and agent items |
| Token usage and context | `thread/tokenUsage/updated` `last` per model call, summed per turn; `modelContextWindow` |
| Resume and earlier turns | Thread ID under the tab's `persistKey` plus its folder; turns the thread hasn't seen are replayed (`.seenTurns`) |
| Stop and live steering | `turn/interrupt`; `turn/steer` |
| Agent policy and Home | Every approval request goes through `CodexBackend.decide` and `AgentPolicyGate`: read-only seats (Codex `read-only` sandbox) allow plain reads only; other tabs get the agent policy, then Home's rules for Home and child tabs, then child-tab resource turns. Act on my behalf or Settings > Codex > Permissions keeps `danger-full-access` but switches approvals to `untrusted`, so every command, edit and MCP call still reaches Cantrip (`never` only when the policy is turned off). Policy deny rules also go into `~/.codex/rules/cantrip.rules`. A non-read command that ran without a request stops a Home run |
| Per-tab, Home task and backup models | `model/list` through a short-lived app server (`CodexModelFetcher`), `codexModelSettings`, `turn/start` `model`/`effort` |
| Usage limits and screens | `codexErrorInfo` → `.usageLimit` (`codex/usageLimitExceeded`), reset from the last `account/rateLimits/updated`; `account/rateLimits/read` → `CodexUsage`, `copilotUsage.codex` |
| Shared MCP servers | `MCPBackendConfig.codexArgs` `-c` overrides on the app server; tool calls come back as `mcpServer/elicitation/request` |
| Subagents | Shown from agent items; `canCancel` is false |
| Auto routing, queue plans, consolidation, OpenAI-compatible API | Unavailable: no tool-free one-shot mode (the shell can't be turned off) |

Context such as memory, location, calendar, files, screen and continuity is added to
`request.prompt` by `ChatSession.composeContext` and `prepareMemory`, and a paired device's
location note (`takeClientContextNote`) goes into `send()`'s hidden preamble, so a backend gets
it without extra work and must not add it again.

## 3. Wire it in on macOS

Add the backend in this order. Many `switch` statements over `BackendKind` have a `default:`
branch that quietly treats an unknown backend as Copilot, so the compiler won't list them all.
Search for an existing backend and decide each hit by hand:

```sh
grep -rn "\.antigravity\b" Sources Tests Clients/CantripGatewayMac/windows/src
grep -rn "default:" Sources/Cantrip/ClaudeModels.swift Sources/Cantrip/SessionModelSettings.swift
```

1. **Kind and settings.** Add a case to `BackendKind` in `Settings.swift`. Add settings for the
   path, model, effort and permission mode, plus the model catalog with its refresh error and
   in-flight state. Find the executable through `ToolLocator` (see section 4, "Launching").
   Give the catalog a Refresh Models action in both `Launcher/LauncherSettingsView.swift` and
   `SettingsManifest.swift` (`refresh<Name>Models`), and drive the model and effort pickers
   from the catalog rather than a hard-coded list.
2. **Backend class** in `Sources/Cantrip/Backends/<Name>Backend.swift` that conforms to
   `Backend`, and to `CantripHomeGuardedBackend` if it can check tools. Take `persistKey`,
   `readOnly`, `modelOverride` and `effortOverride` in its initializer, like `AntigravityBackend`.
3. **Sessions.** In `ChatSession`, create the instance with a `TabDefaults` key and add it to the
   backend switch, the guarded-backend lists, `reset`, `backendKeepsSession` and the per-tab
   model override block. Set `tabID`. Add council seat keys in `TabDefaults` and include them in
   its cleanup.
4. **Models.** Add a `<Name>Models.swift` loader, the catalog in `ClaudeModels.swift`
   (`tabModelBackends`, `tabModelCatalog`, `tabModelDefaults`, `refreshTabModels*`), a field in
   `SessionTabMetadata`, labels in `SessionModelSettingsView`, `CantripHomeTaskModels`, and
   inheritance in `ChildTabCoordinator`. Refresh at launch in `AppDelegate` when installed.
5. **Policy.** Add the backend to `CantripHomeApproval.chosen(for:)`, plus a
   `CantripHomeActionRequest` initializer (`AgentActionRequest.swift`) that converts its tool
   calls, including the paths reads and writes touch and the MCP server and tool. Send every
   tool call, in every tab, through `AgentPolicyGate.decide` and handle its four outcomes:
   `.deny` (refuse with the reason and emit `AgentPolicyGate.denialActivity`), `.ask` (Cantrip's
   approval card; remember the `scope` for the turn), `.allow` (run without the CLI's own
   prompt) and `.prompt` (the CLI's usual approval, as before). Act on my behalf must not skip
   the check: launch the CLI so tool calls still reach Cantrip, and let the gate approve. Map
   the policy's deny rules into the CLI's own configuration in `AgentPolicyBackstop.apply`
   (backed up, marked, and replaced on change) and its existing allow rules into
   `AgentPolicyImport`. If tools can't be checked one at a time, Home must not run unattended on
   it (see `BackendFallback.target`, which keeps Home runs off Copilot Remote).
6. **Limits and usage.** Emit `.usageLimit` from the CLI's structured error, and add phrases to
   `UsageLimit.phrases` only as a last resort. Add a usage reader and state to
   `UsageTracker`/`CopilotUsage`, and a view in `CopilotUsageView` shown from `LauncherView`.
7. **Routing.** Add a `MessageRouter.Provider` case and a `routerProvider` branch, or return
   `.unavailable` with a reason.
8. **Commands.** Add a `BackendCommandFamily` case, built-ins in `BackendCommands`, discovery in
   `BackendCommandDiscovery` (skill folders, `cliNames`), and the catalog key.
9. **UI.** Settings section, icon, model labels and council menu in `LauncherView`; also
   `PluginPanelData`, `AppSettings.backendLabel`, and the aliases in `CLIServer` and `HostControl`
   (the `limitFallbackBackends` names and error text). A backend with a model picker
   (`AppSettings.tabModelBackends`) can be pinned to a model and effort as a usage-limit backup
   (`limitFallbackModels`, `AppSettings.fallbackRun`), so its catalog must list real models with
   their efforts.
10. **Hooks or helpers** that the CLI runs as a separate program dispatch from `main.swift`
    (see `AntigravityHook.helperArgument`).

## 4. Behaviour rules

Each rule below was broken by at least one backend first. Check each one with a test or a
live run.

**Launching**
- Every feature runs the same binary. Copilot was once found four different ways, so tabs,
  the model list, routing and memory upkeep could run different installs. Use
  `ToolLocator.shared`, which accepts only absolute executable paths and doesn't cache misses,
  so a CLI installed later is found (a22565a).
- Run the signed CLI binary, not a per-version runtime inside it. Copilot's runtime path changed
  with every self-update, and the keychain sign-ins it saved belonged to a path that no longer
  existed (5044094). MCP OAuth sign-ins only work from the binary that saved them (c9a0739).
- Build the child's PATH with `ToolPath`, which keeps the caller's order and adds only the
  missing tool folders (91af48f).
- Copilot SDK compatibility lives in `CopilotRuntime.sdkScript`, shared by chat, commands,
  model discovery and quota lookup. CLI 1.0.113 renamed `forStdio` to `forSpawnedStdio`,
  requires `mode: "coding-agent"` and `runtime`, and groups session options (including
  permissions, tools, memory and events). Adapt all of them together: fixing the factory alone
  can leave approvals or streaming disconnected. Keep tests for both SDK shapes.
- Read a helper command's output while it runs (`ProcessRunner`). A pipe holds 64 KB, and a
  command that prints more never exits (6b34f7c).
- Don't look up a missing CLI through a login shell on the main thread. Nothing is cached when
  it isn't found, so a Mac without the CLI paid seconds on every usage refresh (933def2).

**Turns**
- Send exactly one `.done` or `.failure` per turn. After a cancel, a dying process must not send
  events into the next run, which SIGKILL can reach seconds late (e4fae56). After an in-band
  interrupt, drop the stopped turn's trailing events (b74702b). Match them by turn ID: Codex
  can finish the stopped turn after the next one starts (933def2).
- Stop in-band when the CLI allows it, so the process and session stay warm (Claude's
  `control_request`, b74702b).
- Send `.heartbeat` for progress-only events. A Claude build that sent only `tool_progress` for
  15 minutes was killed by the inactivity watchdog (751f6eb).
- A turn that stops on a limit error ends as a failure, not a reply (86abf76).
- A turn that ends with no text, no reasoning, no tool call and 0 reported output tokens is a
  failure for every backend (`ChatSession.emptyTurnFailure`): the user sees why and the fallback
  order applies. Report real token counts, and treat an error result with no reply text, or a
  process that exits mid-turn without its result, as `.failure`. Three Claude Code turns on
  2026-12-19 ended in 0.1 s with 0 tokens and were saved as successful replies.
- Failover is fail-closed (`BackendFailoverClassifier.classify(failClosed: true)` for tabs, tab
  ask and `cantrip` CLI runs): a failure no phrase or code recognises still fails over, with a
  2-minute cooldown instead of 5. Only a full context window, the user's cancel, Cantrip's own
  refusals and the Mac being offline stay put. Phrases and codes refine the kind and reset time;
  don't rely on them for the decision. A turn that already made progress continues on the backup
  through the interrupted-run path (its steps, "don't redo"), never a replay (`GatewayFailoverTests`).
- Usage reads mark a used-up backend before a send with `markLimited(predicted: true)` (Copilot's
  allowance with no overage, Claude, Codex and Antigravity windows). Routing skips it while another
  backend can run; a reading alone never blocks the last one left (`BackendFallback.next(lastResort:)`),
  and a refused run's limit isn't downgraded by a later reading that still shows its window full.
  A model whose catalog context window is smaller than the conversation's last reported context
  is skipped the same way.
- A successful usage read that shows room in the window behind a limit lifts it
  (`BackendLimitTracker.applyReadings`, logged as `usage-limit: <backend> (<scope> models) limit
  lifted: …`), so a plan upgrade or an early reset is picked up by the next read instead of
  waiting out the old reset. The reading must be about the quota that set the limit: the same
  `UsageLimitReport.window` in the same scope. A reading's own limit lifts as soon as a read stops
  calling the window used up. A refused run is stronger evidence: a read overrules it only when
  it was requested after the refusal and shows at least 5% of the window unused
  (`readOverruleRoom`; usage endpoints trail and round), and only once: a run refused after a
  read's lift pins the limit until its reset time. A failed or signed-out read, a window the read
  left out (a merged Codex update, a Copilot bucket with no amount), and a limit whose window
  nobody named (a wording-only refusal, the one-hour default cooldown) lift nothing. An unnamed
  limit gets a window only when a later read shows one full and extends the limit to that
  window's reset; room in that window then lifts it, still on a refusal's terms. Outages and
  the signed-out state are separate and never lifted by a read (`UsageLimitFallbackTests`).
- Every failed attempt is logged (`failover-attempt: <backend · model> failed (<reason>) after Ns`)
  and the backup's telemetry turn carries `fallbackAttempts` (backend, model, a fixed reason
  category, duration; never the error text). `cantrip telemetry summary` and every client's
  Efficiency view show `fallbackReasonSummary` next to the fallback count.
- When the process caused the failure, send `.processExit` (exit status, stderr, the CLI's
  reason) just before `.failure`, or alone when the backend recovered. It is saved as a
  `backend_exit` session event.
- When a CLI sends a turn's text as several messages (progress notes between steps, then the
  answer), start each one on a new paragraph; Codex's ran together (6b128bf).
- Detect a dead runtime instead of waiting for a timeout. If nothing reached the user yet,
  replace the runtime once and resend, resuming the same session. Copilot runtimes crashed
  after 9 to 19 idle hours, so they are restarted after 2 idle hours (8998bf1).
- Free an idle tab's process after the **Free an idle tab's memory** delay, keeping one with
  running agents or commands, and resume the session on the next message (e3ace30, d1549c6).

**Sessions and folders**
- Store the session ID per tab, council seat and model, never globally (6dd4ee5).
- If the CLI ties a conversation to a folder, record the folder with the session. When a tab's
  folder changes (folder picker, or a child tab returning to its parent), start a fresh
  conversation in the new folder (200c958).
- A launch signature (folder, model, effort, permission mode, guardrail) decides when the
  persistent process must restart. A model change resumes the same conversation (d1549c6).
- A backend that keeps its own session still needs the turns it hasn't seen: a tab that ran on
  another backend, a new or lost session, or turns another backend answered. Count what the
  session has seen and add only the rest (bb39eeb).
- A session may refuse to resume while another process still has it open (Codex: "already has
  an active writer"). Fall back to a new session with the turns replayed, not a silent blank
  one (933def2).
- A saved session can disappear (its transcript was cleaned up). Claude Code 2.1.353 answers
  `--resume` for one with a single error `result` that has no `result` text
  (`startup_failure_reason: "resume_target_not_found"`, `errors: ["No conversation found with
  session ID: …"]`) and exits 1. Drop the ID and send the turn once more in a new session with
  the turns replayed; any other startup failure fails the turn with its status and stderr.

**Prompts and agent guidance**
- Put fixed instructions (Home's protocol) in the session's system instructions once, and send
  only per-turn data with each message. On Copilot this cut a Home message from about 117K to
  21K characters, and compaction can't drop it (8b3cd70).
- Add `ReplyVisibility.guidance`, `CardComposer.richCardGuidance(command:)`,
  `RemoteGeneratedImages.agentGuidance` and (for backends that run commands)
  `SimulatorPool.agentGuidance` to the system message (f3ca958). Check where the model's text before a tool call ends up: through Copilot,
  Claude's "narration" blocks arrived only as reasoning, so 101 notes went missing in one
  session until they were shown as reply text (05b8c08).
- Commits and pull requests the backend makes carry no attribution with an email address: the
  public-repo privacy scan rejects every address but `*noreply.github.com` and `@example.com`, so a
  `Co-Authored-By: Claude … <noreply address>` trailer held child-tab merges (2026-12-19). Turn the
  backend's own attribution off in the settings Cantrip passes at launch (`CommitAttribution`;
  Claude Code: `attribution.commit`/`.pr` = ""). Child-tab worktrees also get a commit-msg hook
  (`GitCommitHooks`, `Scripts/git-hooks/commit-msg`) that rejects an address when the commit is
  made; a backend that can't be configured goes in section 9.
- MCP servers come from Cantrip's shared list (`MCPBackendConfig`), never from a list of the
  backend's own: add the backend's config writer there, pass `CANTRIP_TAB_ID` to its MCP
  servers (the relay enforces tab switches with it) and honor a scheduled task's limits.
  Credentials stay in the Keychain; a backend config only ever names `Scripts/cantrip-mcp`.
  Set `TabInsight.backendVariable` (`CANTRIP_BACKEND`) to the backend's `BackendKind` raw value
  next to `CANTRIP_TAB_ID` in the process the host starts: the relay takes the outermost one in
  the caller's kernel-verified process tree as its backend. Without it, the relay falls back to
  the backends the host recorded for the tab (`WorkspaceSandboxRuntimeRegistry.recordBackendLaunch`,
  via `ChatSession.runningBackendKind` and council seats); a launch path that does neither gets
  every relayed server refused as "spoofed backend identity" (seen 2026-12-19 after a Copilot
  quota skip to Claude Code; `MCPRelayBackendIdentityXCTests`).
- If the backend runs background agents, add the `watch-`/`side-` conventions in its own terms
  (see `ClaudeCodeBackend` and `CopilotBackend`).

**Skills and project rules** (one source for every backend, so a tab that falls back or switches
backend keeps the same abilities and rules)
- Skills: Cantrip's library (`~/Library/Application Support/Cantrip/skills`) is linked into
  `~/.agents/skills` (Copilot, Codex, Antigravity) and `~/.claude/skills` (Claude Code). A new
  backend that reads `~/.agents/skills` needs nothing; one that reads another folder gets a
  `SkillsLibrary.Target` for it, so `cantrip skills sync` links the library there too. Check
  that the CLI follows symlinked skill folders and add it to `BackendCommandDiscovery`.
- Repository rules: AGENTS.md is each repository's single source (CLAUDE.md only imports it).
  Check which instruction files the CLI reads; if it doesn't read AGENTS.md, add it to the
  CLI's fallback file names (Codex: `project_doc_fallback_filenames`) rather than copying rules.
- Folder rules kept in Cantrip (`FolderInstructions.guidance(for: workdir)`) go in the session's
  system instructions once, like Home's protocol, and in its launch signature so an edit reaches
  the next message. A CLI without a system-prompt option gets them ahead of the conversation's
  first message, and again when they change (`AntigravityBackend.withFolderRules`). If the CLI
  also reads parent-folder CLAUDE.md files, exclude the rules' mirrors (Claude:
  `--settings {"claudeMdExcludes": …}`) so nothing loads twice.
- Slash commands reach the backend exactly as typed, with no memory or context added. Refuse
  commands that bypass Cantrip's approvals or break remotely, including aliases. Map the CLI's
  `/model` to the tab's model settings and its `/clear` to Start fresh (2a2272c).
- Set `CANTRIP_TAB_ID` and attach `RemoteAskpass` to the child process.
- Rewrite internal links the CLI prints that Cantrip's apps can't open into plain labels
  (`TabMentions`, for `conversation://`).

**Tool steps**
- A command the policy refused, or that the CLI reports as failed, ends as `.failed` with the
  reason, never "succeeded" (ec168a6).
- Unfinished steps and subagents end when the turn ends (`ToolActivity.finishing`).
- Give each step a readable title and, for edits, a diff. If the CLI's tool names are new, add
  them to `ToolActivityFactory` (`displayName`, `fileChanges`, `terminalCommand`).
- Show reasoning and steps while the turn runs, not only at the end. `agy`'s stream-json
  carries neither, so Cantrip reads the session's `transcript.jsonl` during the turn and on a
  0.5 s poll (428ce0d).

**Subagents and background work**
- Show a subagent's card when it is launched, not when it starts. Copilot 1.0.88 queues
  background agents, which stayed invisible until then (edd4aba).
- Nest a subagent's steps under it, keep its text out of the reply, and don't let its idle or
  error end the root turn (10af9aa).
- When the root turn ends with background agents still running, keep the run open, take new
  messages, and treat the CLI's own wake-up turn as the run's continuation. Claude's background
  agents once stayed "running" forever (d1549c6, a8df390).
- To turn subagents off, remove their tools from the session instead of asking the model not to
  use them; that also saves their tokens (10af9aa).
- Set `canCancel` only when the backend can stop that one agent (c70aaa8).

**Permissions** (never weaker than Cantrip's policy; see AGENTS.md)
- Every tool call in every tab is checked against the agent policy before it runs, whether or
  not **Act on my behalf** is on. Act on my behalf only decides what happens to calls no rule
  covers. A backup backend must never be able to do more than the main one (00a8443).
- With **Act on my behalf** off, a call the policy doesn't decide gets the CLI's usual
  approval. A permission request the current policy can't approve is denied, not left waiting.
- Keep the per-call check cheap: the policy file is parsed once per change and a shell line is
  judged in under a millisecond (`make test-agent-policy` measures it).
- A hook Cantrip installs for Terminal use must fail open (Copilot treats a crashing hook as a
  denial) and step aside for runs Cantrip starts (`CANTRIP_POLICY_HOST`, ccd409f).
- Read-only council seats run the backend's safest native mode, and Cantrip still denies
  anything that isn't a read, even if the server would allow it (1c1b362, ec439d1).
- Cantrip Home's rules are enforced on the host for every backend, and follow the approval
  mode chosen for that backend. A backend whose tool calls Cantrip can't see fails closed for
  unattended runs (fd7faaa, d774fe6).
- Don't write config into the user's projects. If the CLI only reads hooks from a project or a
  global file, add one Cantrip entry to the global file that does nothing for runs Cantrip
  didn't start (03acc10).
- Count the CLI's tool steps against the checks it asked for. If a tool ran without the check,
  stop the session (03acc10).
- Check text sent into a running task the same way as a command (19ce907).
- Where a platform has no way to check tools (Windows `agy` today), refuse to run without
  actions on rather than run unchecked (7089526).
- Know which reads the CLI asks about. Codex under `untrusted` asks even for `cat`, so tabs allow
  plain reads without a prompt, and Home audits the commands it runs unasked (933def2).

**Models**
- List models from the CLI or API, never by calling a model, and never ship a guessed list.
  Refresh at launch, when a picker opens with a list older than six hours, and from the refresh
  button. A failed refresh keeps the previous list and shows the error (e39ede5).
- Keep the metadata the catalog returns (context window, efforts, context tiers), not just IDs
  (8f8c107). Offer every effort or tier the CLI's help, the API or the current setting accepts,
  so narrowing never hides a working option (acd945a).
- Keep per-tab overrides per backend, because model IDs differ (d1549c6, a1e4a83). An
  unsupported saved value stays visible with a warning; don't reset it silently.
- A Home task whose model isn't available runs on Home's model and its summary says so
  (5062f5b).
- Automatic model tiering (a small model for small tasks) applies only when the user left the
  model on default or auto. A model the user picked is used as picked (c768334).

**Usage limits**
- Detect limits from the CLI's error code or field, not its wording, and make sure any bridge
  passes those fields through: the Copilot bridge dropped them, so a monthly quota error never
  triggered the fallback (825fcfb). Send `.usageLimit` with the reset time just before
  `.failure`.
- Say which models a limit covers. Where the backend keeps a quota per model (Antigravity's
  model groups, Claude's weekly Opus and Sonnet limits), set `UsageLimitReport.scope` and map
  model IDs to it in `BackendLimitTracker.modelScope`, so only that model's backups are skipped
  and the chain can list the backend again with another model. Leave `scope` nil for a shared
  quota (Copilot's premium requests); it then skips every entry of the backend.
- Work out reset times the error leaves out. Copilot's monthly allowance resets on the 1st at
  00:00 UTC, so retrying hourly would fail all month (825fcfb).
- Read limits directly and cheaply every five minutes, without spending quota and without
  refreshing the user's sign-in: Claude's usage API with Claude Code's keychain sign-in (read
  only), GitHub's allowance endpoint with the `gh` sign-in. Keep a slower fallback reader, and
  test that both agree (5c08fdc).
- When the window the current model uses is full, mark the backend limited so new messages go
  to the fallback before the backend refuses one (5c08fdc, 3a04b3f).
- Name the window. Set `UsageLimitReport.window` to the ID the usage read gives that quota
  (`five_hour`, `codex/primary`, `gemini-5h`, `premium_interactions`), in the refusal's report
  and in the read's own, and pass every window a successful read carries to
  `BackendLimitTracker.applyReadings` before marking the full ones. Only then can a read with
  room lift the limit; a limit with no window waits for its reset time. Leave out what the read
  didn't say: a missing window or amount is not room.
- In the Usage Limits screens, show only how much of each quota is used and when it resets
  (used, not remaining: a2832b6). Add the section to the paired usage API so remote clients
  show it too.

**Routing and other helper calls**
- Router calls must be tool-free: block tools outright, or the model may try a command, get
  refused and return nothing. Check the CLI's own record of what it offered the model: Copilot
  ignores an empty `--available-tools=`, so routing sent 20 tools (8.5K tokens) a call until
  `MessageRouter.copilotNoTools` named a tool that doesn't exist (9e9bee6). A CLI with no
  tool-free mode (Antigravity) can still be used when Cantrip's hook denies every tool.
- The OpenAI-compatible API (`OneShotCompletion`) runs the same kind of call for other apps: no
  session, tools, MCP servers or files, images passed natively (`--attachment`, image blocks),
  and limits read from the same structured fields as tabs. Add the backend to
  `OneShotCompletion.run` or to `unsupportedReason`.
- Time out after the CLI's real startup time plus the answer, measured live (`agy` takes 5 to
  11 seconds to start, so it gets 25 seconds). Measure the success rate over about 20 live
  tries (daa63fe).
- If a helper call would send the user's messages or memory to a provider they didn't choose
  for that tab, make it an opt-in setting that is off by default (291336e).

**Privacy**
- Turn the CLI's own memory off for everything Cantrip starts (`CLIMemory`); Cantrip Memory is
  the only durable store. If the CLI has no switch, check that facts don't carry between its
  conversations and record that in `docs/privacy-and-memory.md`.
- Private Local tabs never reach a cloud backend. Private tabs follow `MemoryStore`'s rules.
  Never log prompts, secrets or tokens. Secrets the agent asks for use the secure prompt, never
  the chat (eed73f0).

## 5. Parity sweep

Run this when adding a backend, and again whenever a feature is built for one backend. Claude
Code missed every item on this list until d1549c6 and bb39eeb. For each row, the new backend
either matches or the gap goes in section 9.

- Background agents, `watch-`/`side-` conventions and wake-up turns
- Stopping one subagent, and subagent cards with nested steps
- Per-tab model and effort, Home task models, child tab inheritance
- Home's protocol in the system instructions; Home's tool checks
- Child tabs taking Simulator and build turns
- Earlier turns replayed when the session hasn't seen them
- Shared MCP servers
- Idle process release and resume
- Context window size and token breakdown
- Live steering and "send now"
- Slash commands and skills
- Shared skills library (`cantrip skills list` shows the backend) and folder rules in the guidance
- Usage reading, limit codes and fallback
- Reply visibility and card guidance (`weather` and `card` blocks; a tool card from a real tool result)
- `CANTRIP_TAB_ID` and `RemoteAskpass`

## 6. Other platforms and clients

- **Windows** (`windows/`): add a `BackendId` and argument builder in `src/main/backends.ts`,
  allow it in IPC validation, the renderer picker and `src/shared/types.ts`, and add tests in
  `tests/backendPolicy.test.ts`. Validate privileged IPC in the main process.
- **Paired clients**: the host's Remote API carries backends, models, usage
  (`/api/v1/copilot/usage`) and fallback (`/api/v1/usage-fallback`). Keep new fields additive
  and optional so older clients still decode them. Then update Cantrip's Home window
  (`Clients/CantripGatewayMac`), Cantrip Agent for iPhone/iPad (`Clients/CantripIOS`),
  Gateway Windows (`Clients/CantripGatewayMac/windows`) and the browser/Mac Remote, in the same
  commit when the change spans them. A host feature isn't
  done until each client shows it or deliberately leaves it out.
- **Plugin manifest**: keep the schema compatible across platforms.

## 7. Tests and live verification

### The backend contract

What Cantrip expects of any agent backend is in one place,
[`Specs/turn-events/backend-contract.v1.json`](Specs/turn-events/backend-contract.v1.json), next to the
turn-event contract. `BackendContractXCTests` replays each of its 18 cases through every backend's real
adapter, from the sanitized wire in `Specs/turn-events/fixtures/backends/`: no model call, token or
network. It runs in `make check` on a Mac, in CI and in the verification gate; `make test-backend-contract`
runs it alone. Linux checks only that the files belong together. The suite's own table, 2026-12-24:

<!-- backend-contract-table -->
| Item | Copilot | Claude Code | Codex | Antigravity | Local Model |
|---|---|---|---|---|---|
| text | pass | pass | pass | pass | pass |
| thinking | pass | pass | pass | pass | pass |
| tool | pass | pass | pass | pass | pass |
| usage | pass | pass | pass | pass | pass |
| limits | pass | pass | pass | unsupported | unsupported |
| stopReason | pass | pass | pass | pass | pass |
| error | pass | pass | pass | pass | pass |
| limitReason | pass | pass | pass | pass | unsupported |
| refusal | pass | pass | pass | unsupported | pass |
| cancel | pass | pass | pass | pass | pass |
| timeout | pass | pass | pass | pass | pass |
| denied | unsupported | pass | pass | pass | pass |
| unknownReason | pass | pass | pass | pass | pass |
| steering | pass | pass | pass | unsupported | unsupported |
| images | pass | pass | pass | pass | unsupported |
<!-- /backend-contract-table -->

`tool` covers a tool's start and its result, both succeeding and failing. *Unsupported* is declared, with
the reason, under `backendContract` in
[`capabilities.v1.json`](Specs/turn-events/capabilities.v1.json); nothing is skipped. An item declared
unsupported that turns out to work fails too. Copilot Remote and ACP are in `notCovered` there, with why.

`limitReason` to `unknownReason` cover why a turn ended. An adapter ends every turn with
`BackendEvent.ending(_:failure:)`, which sends one `.turnEnd(TurnEnd)` just before `.done` or `.failure`:

- `reason` is one of `TurnEnd.Reason` (`Backends/TurnEnd.swift`). Map the backend's own code, status or
  finish reason to it; `code` keeps that code and `message` the backend's own words, unchanged.
- A cause the backend doesn't state is `unknown`. Don't guess one: `unknown` with the raw text is right.
- Retry, failover, limits, the queue and the clients act on `reason`; none of them should read the wording.
- A new reason is added to the enum, never renamed: the raw values are saved and on the wire.

For a new backend, or a new CLI version whose wire changed:

1. Add `Specs/turn-events/fixtures/backends/<backend>.json` with a wire for every case. `source` says
   where each came from: `recorded` from a real run, the vendor's `schema`, a shape already in the `repo`, or
   `documented`. Prefer recorded. Never commit a raw recording: replace names, paths, IDs and prompts.
2. Declare every item in `backendContract.backends`: `true`, or the reason the backend can't. `make check`
   fails while a `BackendKind` is in neither `backends` nor `notCovered`.
3. If its transport is new, add a role to `Specs/turn-events/replay_agent.py`.
4. Run `make test-backend-contract`, fix the adapter rather than the case, and copy the table here
   (`make check` compares its rows with the declarations).

### Other tests

Add unit tests next to the existing ones in `Tests/SessionTabTests/` (`ClaudeBackendTests`,
`Antigravity*Tests`, `UsageLimitFallbackTests`), and register them in its `main.swift`:

- stream parsing from saved fixtures: text, reasoning, tools, results, errors and cumulative usage
- argument building for each permission mode, model, effort and resume case
- tool-call policy: read-only, ask, Home attended and unattended, an unchecked tool, and the
  agent policy under Act on my behalf (a deny rule refuses with a visible step, an ask rule
  shows one card, an allow rule skips the CLI's prompt; see `AgentPolicyGateTests`)
- turn lifecycle: one terminal event, late events after cancel, interrupt, heartbeat
- folder change and reset
- model list parsing and labels
- usage parsing and limit detection, with and without a reset time

Also extend `Tests/MessageRoutingTests`, `Tests/ConsolidationTests`, `Tests/BackendCommandTests`,
`Tests/ToolPathTests` and `Tests/SessionTabTests/CantripHomeGuardrailTests.swift` where the
backend appears. Run `make test` and, for Windows changes, `npm test` and `npm run typecheck`
in `windows/`.

Then do a live check with the real, signed-in CLI. Record the CLI version and the results:

1. A three-turn conversation that remembers the earlier turns, survives a Cantrip restart, and
   survives Stop.
2. A tab that ran on another backend, switched to this one, still knows the earlier turns.
3. A tool call with actions off (Cantrip asks), one denied (shown as failed), and one with
   actions on. Then `CANTRIP_POLICY_LIVE_TEST=1` (add the backend to `AgentPolicyLiveTests`):
   with Act on my behalf on, a delete outside the tab's folder is refused, an ordinary command
   runs without a prompt, and an ask rule shows one card.
4. A read-only council seat that tries to edit (refused).
5. A tab whose folder changes, then runs `pwd`.
6. A command that runs over 15 minutes without output (not killed by the watchdog).
7. The model list matches the CLI's own; a per-tab model change takes effect.
8. The Usage Limits screen matches the CLI's own usage command.
9. About 20 Auto-routing tries; note the success rate.
10. A Home task and a child tab on the backend.
11. A background `watch-` agent, if supported: the run stays open and resumes when it ends.
12. The same tab viewed from Cantrip Agent, the Mac's Home window and the browser Remote.

Delete the test chats and scratch files afterwards, and point any global hook back at the
installed Cantrip. After the CLI updates itself, repeat items 1, 3 and 11.

## 8. Documentation

Update [docs/backends.md](docs/backends.md) (setup, permissions, limits, models), and
[docs/headless.md](docs/headless.md), [docs/remote-control.md](docs/remote-control.md) and
[docs/cantrip-home.md](docs/cantrip-home.md) where behaviour differs. Also update the backend
list in `README.md`, the table in [docs/windows.md](docs/windows.md), and the gaps table
below. When a fix teaches something new, add it to section 4 with its commit.

## 9. Known gaps in current backends

See [prompt measurement coverage](docs/prompt-efficiency.md). Emit a call sample
only for an identifiable provider invocation. Do not divide aggregate usage
by call count, infer cache misses from edited text, or classify an uncalibrated
model alias as its current provider default. CLI-owned history and tool schemas
are not necessarily visible to the host.

The shared directory exports `cantrip_connectors` through `MCPBackendConfig` for
Copilot, Claude Code, Codex and Antigravity. It is a host relay, not a list of
account servers. The Mac rechecks the active tab and backend after fallback.
`ConnectorXCTests` covers export and scope intersection. Generic ACP, independent
Windows hosts, Private Local and scheduled runs do not receive directory grants.
The browser Remote on Windows can manage the Mac's directory.

Checked against `main` on 2026-10-31; Copilot SDK compatibility updated for 1.0.113 on
2026-11-17. Fix these when working on the backend, and update the table when you do.

| Backend | Missing |
|---|---|
| Antigravity | Delete Message leaves agy's own conversation files unchanged (it only starts a new conversation); a system prompt: `ReplyVisibility`, card guidance for `weather` and `card` blocks (Home's protocol has it), `SimulatorPool` and `watch-`/`side-` guidance are missing, and Cantrip's folder rules go ahead of a conversation's first message instead (again when they change); per-tab MCP switches for local servers (agy reads MCP servers only from `~/.gemini/config/mcp_config.json`, which Cantrip writes); `RemoteAskpass`; `.usageLimit` from a run's error (limits are detected only from the usage read and phrase matching); `.heartbeat`; stopping one subagent; live steering (the CLI has none); build cards get no `[n/m]` steps and transfer cards no streamed progress, and neither is checked live |
| Claude Code | Stopping one foreground Task subagent (the CLI can stop only background agents); Delete Message scrubs only the tab's current session file, not earlier sessions' files or subagent transcripts; build cards get no `[n/m]` steps and transfer cards move only when the agent reads a background shell (`BashOutput`) or the command ends (stream-json sends no command output until the step ends) |
| Codex | Delete Message scrubs only the tab's current thread's rollout file; `watch-`/`side-` background agents and wake-up turns (Codex's agents end with the turn); stopping one subagent (no API); Auto routing, queue plans, Done-when checks and memory upkeep (no tool-free one-shot mode wired); idle process release (each tab's app server stays up); shared servers that sign in through Cantrip's relay not yet run live (local `-c` servers were); Windows still runs `codex exec`; build cards not yet checked live |
| Commit attribution | Codex adds `Co-authored-by: Codex <noreply address>` when the account's server-side `commit_attribution_enabled` is on (`codex-rs/ext/git-attribution/src/policy.rs`); there's no `config.toml` key or `-c` override, and its injected instruction overrides prompts that disable it. Turn it off in the Codex/ChatGPT workspace settings; until then the commit-msg hook rejects those commits at commit time. Copilot adds the signed-in user's `…@users.noreply.github.com` co-author, which the scan allows. Antigravity's CLI has no attribution text. Repositories without `Scripts/git-hooks/commit-msg`, and a repository that already has its own commit-msg hook, get no hook |
| Backend contract | Local Model has no steering, no images (attachments are left out for it) and no limits; Antigravity has no steering and no structured limit. Local Model's fixtures follow the documented OpenAI stream, not a recording. Normal turns of Codex, Copilot and Antigravity follow vendor schemas and shapes already in the repo; their limits and Antigravity's refused model are recorded. Copilot doesn't say when a denial ended the turn; Antigravity only marks the tool step its own permission check refused, so Cantrip reads that reason from the step's error (the shape is agy 1.6.6's saved transcript, not a recorded stream; which `result` status follows wasn't seen); Antigravity doesn't say when the model refused, and Local Model has no plan limit to report: those ends stay `unknown` with the raw text. Except for the recorded usage limits, the wires for why a turn ended follow vendor schemas, changelogs and docs. Copilot Remote and ACP send a reason but aren't replayed; the Windows host's own adapters send none yet |
| Copilot, Codex, Antigravity, ACP | `.processExit`: a failed run's exit status and stderr aren't saved as a `backend_exit` session event (only Claude Code sends it); an empty turn is still caught by `emptyTurnFailure` when it reports 0 output tokens |
| Failover (all backends) | Context windows come only from the Copilot and Claude Code catalogs (`BackendCapacity`): Codex, Antigravity, ACP and a local model in the fallback order have none, so they're never skipped for size (a local model needs a window setting before it joins the order); failed-attempt telemetry covers tabs (Home, child and project tabs), not tab ask, `cantrip` CLI runs, :11439 or voice, which log their attempts only |
| Usage-limit lifting (all backends) | A usage read lifts only a limit whose refusal named its window. These name none and wait for their reset time or the one-hour default cooldown, unless a later read shows a window full and extends the limit to its reset: Antigravity's whole-backend limit from "Individual quota reached" when the last read showed the model's group with room (agy sends no error code or group); a Codex refusal whose rate-limit snapshot shows no full window; Copilot's `rate_limit` codes (the read shows only the allowance); Claude's `billing_error` and a `rate_limit` message with no rejected rate-limit event; every limit matched by wording alone. Copilot Remote's limits are never read. A window that disappears from the read after a plan change (a per-model weekly limit the new plan doesn't have) counts as missing data, not room. After a run is refused on a window a read had lifted, a second plan change inside the same window is picked up only at the reset time or with "Try every backend again". Not checked against live provider reads: how far each usage endpoint trails a refusal, and whether 5% is the right margin for each |
| Context checkpoints, Antigravity (macOS) | Missing: a message into a running `agy -p` turn. Fallback: the checkpoint request rides the next tool result Cantrip's MCP relay returns to the tab (`ToolResultNotes`, via the `cantrip-mcp` shim's `CANTRIP_TAB_ID`), so a turn that calls no relayed MCP tool after the request keeps its context, and a command or sub-agent in the same tab that calls one first takes the request instead (the engine then retries 20 tool calls later). Usage is native (each `PLANNER_RESPONSE` step), reset native. agy's own background agents aren't tracked |
| Context checkpoints, ACP (macOS) | Missing: a message into a running `session/prompt` and per-call usage. Fallbacks: the request is appended to the output of the next finished terminal Cantrip runs for the agent (`terminal/output`; the MCP relay doesn't reach ACP agents, which get `mcpServers: []`), so a turn that runs no host terminal keeps its context; context is estimated as 20,000 + characters/4 of Cantrip's transcript of the session and the segment is marked `estimated: true` in telemetry (tool output is clipped there, so the estimate runs low). Reset native (`session/new`). Background work not tracked |
| Context checkpoints, Codex (macOS) | Native (`turn/steer`, `thread/tokenUsage/updated`, new thread on reset); background work isn't tracked (Codex's agents end with the turn) |
| Context checkpoints, read-only seats (all backends) | Council seats are left out on every backend (`turnCapabilities == .unsupported`) |
| Context checkpoints, Windows host | Claude Code (stdin user message) and Codex (`turn/steer`) are native; nothing of a turn outlives its CLI process, so background work isn't tracked. Copilot (driven over ACP) and Antigravity (`agy -p`) take no mid-turn message, and the Windows host has no MCP relay or host terminal to carry a tool-result note, so their turns keep one context. Generic ACP isn't hosted on Windows. The Windows policy is read from `CANTRIP_CONTEXT_CHECKPOINTS`, `CANTRIP_CHECKPOINT_CONTEXT_TOKENS` and `CANTRIP_CHECKPOINT_MIN_TOOL_CALLS` (no Settings UI yet), and segments live in the run journal and the user message's `promptUsage`, not in a `cantrip telemetry turns` row |
| Copilot Remote | Delete Message can't reach the remote server's session; Cantrip only starts a new one |
| ACP (generic JSON-RPC 2.0 stdio) | Live mid-turn steering (`injectMidTurn`), subagent cancel, structured provider usage/quota polling (`UsageTracker` / `CopilotUsage`), and tool-free one-shot routing / OpenAI endpoint calls depend on optional vendor extensions not standardized in core ACP v1 (each fails cleanly or falls back); Delete Message starts a fresh ACP session rather than mutating third-party agent storage; Windows local host support is macOS-only so far |
| Agent policy | Reads that Codex runs on its own under `untrusted` (`cat`, `ls`) never reach Cantrip, so read and `any` path rules can't stop them on Codex; deletes done inside an interpreter (`python3 -c 'os.remove(…)'`) aren't matched by `deletesOutside`; the Windows host judges only deletes whose paths stand in the command and has no `cantrip delete` card; Claude Code and Codex in Terminal get only the deny rules they can express (plain command prefixes, whole MCP servers, `~` paths) |
| MCP relay, remote servers (all backends) | Streamable HTTP now streams replies event by event (idle rule: 300 s, 30 min for `tools/call`, reset by any byte), opens the server's GET stream (405 = none), resumes dropped streams with `Last-Event-ID`, renews a session the server forgot (404, once) and turns a 403 `insufficient_scope` into a sign-in that asks for the scope (`MCPStreamableHTTPXCTests`). A remote server's `sampling/*` requests are refused in the relay. Still missing: other server requests (`elicitation/create`, `roots/list`) are passed to the backend CLI as-is, so whether they're answered depends on that CLI, and `roots/list` isn't withheld from sandboxed tabs; a connector's 403 `insufficient_scope` only asks for a plain sign-in again (connectors never request scopes); the legacy HTTP+SSE transport (2024-11-05 `endpoint` event) isn't spoken; resumption isn't checked against a live third-party server yet |
| Windows (all) | Structured events, conversation resume, usage fallback, model tiers, the agent policy and build cards in its own tabs (see docs/windows.md) |

Last live check of Copilot SDK compatibility: 2026-11-17, CLI 1.0.113 with `gpt-6.1-sol`,
using `CopilotSessionBridge`'s script. Passed: startup, streamed reply, immediate steering,
both markers recalled in the next turn, denied file creation, and approved file creation after
stopping the runtime and resuming its session. Model catalog, quota and session command discovery
also passed through their actual helper scripts without model calls. Test sessions were deleted.
A request through the updated installed engine (`cantrip --backend copilot`) also passed.
The GUI and paired-client UI were not checked.

Last live check of the agent policy: 2026-10-31, `claude` 2.1.312, Copilot CLI 1.0.105,
`codex-cli` 0.166.0 and `agy` 1.4.12 (Gemini 3.8 Flash, as the automatic pick was at its weekly
quota), through each backend class with Act on my behalf on (`CANTRIP_POLICY_LIVE_TEST=1`). On
every backend `rm` of a file outside the tab's folder was refused with a "Blocked by Cantrip policy
(deletes-outside-workspace)" step, `touch inside.txt` ran with no card, and the ask rule showed
exactly one card and ran after approval. Not yet run in the restarted app or from the clients.

Last live check of Codex: 2026-10-31, `codex-cli 0.166.0`, ChatGPT free plan, through
`CodexBackend` (`CANTRIP_CODEX_LIVE_TEST=1`). Passed: items 1 (three turns, restart, Stop), 2,
3 (asked and approved, denied and shown as failed, Act on my behalf without prompts), 4, 5, 7
(`model/list` matches the CLI's three models and efforts; a per-tab model runs), 8 (one 30-day
window, read without a model call), 10 (Home's policy blocked `sudo` without asking), and a
shared local MCP server's tool after approval. Item 12 in the running app (build
`v1.1.12-18`): a Codex tab ran a shell command and a tool from the shared MCP list, and showed the
same in the browser Remote and the Mac's Home window; it found the reply's messages running together (fixed
in `6b128bf`). Not run: 6 (15-minute command), 9 (Auto routing is unavailable), 11 (no background
agents), and item 12 in Cantrip Agent on iPhone.

## Done checklist

- [ ] Section 1's questions answered, with the CLI version and saved fixtures
- [ ] Section 2's table filled in; every unsupported row fails with a clear message
- [ ] Every `BackendKind` switch and `default:` branch reviewed
- [ ] Section 4's rules covered by tests or the live check
- [ ] Section 5's parity sweep done, with gaps recorded in section 9
- [ ] Windows and paired clients updated, or the gap recorded in docs/windows.md and the table above
- [ ] `make test` passes (and the Windows suite, if touched)
- [ ] Live check in section 7 done and recorded; test data cleaned up
- [ ] Docs and the gaps table updated
