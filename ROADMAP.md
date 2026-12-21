# Cantrip Roadmap

Current product and engineering status grounded in `main` (updated December 2026).
For step-by-step usage see the [User Guide](docs/README.md) and
[Feature Map](docs/feature-map.json).

---

## Shipped on `main`

### Cantrip Home, Specialist Agents & Familiar

- **Cantrip Home:** Permanent orchestration conversation with dynamic task
  workspaces, scheduled tasks (interval, weekday, and monthly), **Upcoming**
  deferred turns and waiters (`cantrip schedule`), **Artifacts** file
  collection, **Builds** over-the-air install view, live-updating native
  **Views**, and proactive **Suggestions**.
- **Specialist Agents & Shared Rule Library:** Named personal and coding
  specialists with scoped MCP tools, collaborators, owned Spaces and Tasks,
  per-agent model tiers, and `cloudAllowed` / `localOnly` privacy modes.
  Includes the conversational **AI Agent Creator**, `cantrip-agent` /
  `cantrip-rule` chat blocks, a reusable **Shared Rule Library** (soft Guidance
  + deterministic Guardrails), parallel delegation with collapsible
  `Working` / `Complete` cards and formatted Markdown modal readers, automatic
  **Summary / Consolidated** main-conversation synthesis, and an enforced
  personal/coding firewall with an exact-path read/exec allowlist.
- **Familiar & Interactive Spaces:** Dedicated personal companion experience
  (**Familiar Atmosphere** on iOS/iPhone Duo, macOS Home Window, and Web
  `/familiar`) with 3-tier dynamic widgets, Team rooms, Connect hub, proactive
  **For You** cards, and agent-authored **Interactive Spaces**
  (`cantrip-space://` offline HTML/CSS/JS micro-apps running under a zero-egress
  CSP with a typed `window.cantrip` state/action bridge and native confirmation
  dialogs).

### Multi-Client & Cross-Platform Parity

- **macOS Host & Embedded Home Window:** Keyboard-first `⌥Space` Launcher,
  headless background engine, and the embedded 3-column **Home Window**
  (`CantripHomeWindow.bundle`, retiring the standalone Gateway Mac DMG) with
  zero-pairing local access and multi-Mac switching.
- **Cantrip Agent & Familiar (iPhone, iPhone Duo, iPad):** Native SwiftUI
  clients with adaptive folded/unfolded iPhone Duo layouts (navigation rail,
  collapsible sidebar, hardware/camera clearance), interactive swipe navigation,
  rich cards (weather, interactive maps/places, link previews, menus, live build
  ETA cards), full-screen zoomable image viewer with Copy Image, Face ID /
  Touch ID approvals, **View Mac** remote desktop, weak-signal cellular
  resilience (idempotent sends, compact ACK, local Outbox, adaptive reconnects),
  and ordered **Direct LAN (TLS-PSK) → Primary HTTPS → Fallback HTTPS** failover
  with Keychain-stored Cloudflare Access service tokens.
- **Apple Watch Companion:** Full-screen animated mascot face (`Idle`,
  `Listening`, `Thinking`, `Speaking`), OLED Pendant Always-On Display,
  voice-only P-256 signed listener (`WatchInternetRoute`), optional Watch GPS
  forwarding, and grounded declarative **Watch Surfaces** pushed over WebSocket.
- **Browser Remote:** Host-served web client with `/familiar` Atmosphere parity,
  Live Inspector, Autonomy views, Activity timeline, and Queue management.
- **Unified Cantrip for Windows (Electron, `Clients/CantripGatewayMac/windows/`):**
  Single desktop app combining a full local Windows host ("This PC": multi-tab
  sessions, durable JSONL `RunJournal`, Claude Code / Copilot ACP / Codex
  `app-server` / Antigravity / Private Local backends, persistent PowerShell
  terminal, Agent Policy, Cantrip Hooks, Autonomy Goals/Decisions/Leases, Home
  scheduler, Memory/MCP/Skills, Git worktree child tabs + Pre-Merge Gates,
  encrypted LAN TLS-PSK & Tailscale Serve HTTPS pairing, `Alt+Space` global
  shortcut, System Tray, verified in-app updates, and local Named Pipe
  `cantrip` CLI) with remote client access and 3-column UI parity (Live
  Inspector, Specialist Agents, Interactive Spaces).

### Full-Duplex Voice & Custom Mascots

- **Dual-Brain Full-Duplex Voice:** Low-latency streaming voice with barge-in,
  jitter pre-roll, off-main-actor audio ingress, and warm multi-turn sessions
  across iPhone, iPhone Duo, Familiar, and Apple Watch — combining an optional
  local Speech I/O worker (VAD, STT, streaming TTS) with a fast conversational
  voice brain and a tool-capable background brain.
- **Mascot Library & 6-State Generator:** Built-in animated mascots plus
  AI-designed 6-state animated SVG mascot generation (from prompt or image
  import) with SVG sanitization, headless PNG rasterization, and sync across
  Mac, iOS, Familiar, and Apple Watch (`cantrip mascot`).

### Autonomous Orchestration, Backends & Durability

- **Multi-Backend Harness & Dynamic Model Tiers:** Claude Code, GitHub Copilot
  CLI (persistent SDK session bridge with session persistence/resume + Copilot
  Remote ACP), OpenAI Codex CLI (`app-server`), Google Antigravity (`agy`), and
  Ollama / OpenAI-compatible local model servers with dynamic
  **Fast / Standard / Deep** tiers, automatic outage/quota failover
  across backup models, Continue-after-backend-switch, strict **Private Local**
  mode, and a local OpenAI-compatible API endpoint.
- **Backend Health Monitoring & Self-Updating CLIs:** `BackendStatusMonitor`
  probes CLI installation, version, auth state, and quota at launch, every 30
  minutes, and after sign-in errors; skips unavailable backends during routing
  and fallback; and surfaces in-app device-code/terminal sign-in plus verified
  CLI auto-updates with rollback (`BackendUpdater`).
- **Append-Only `RunJournal`, Queue Controls & Graceful Restart:** Crash-tolerant
  per-session JSONL run journal (stored in Cantrip's local cache directory)
  recording streaming output, tool lifecycles, diff artifacts, policy approvals,
  and queue mutations (`cantrip runs`, `cantrip queue`), paired with graceful
  restart (`cantrip restart`) that respects quiet windows, checkpoints active
  runs, and resumes interrupted turns strictly before draining queued prompts.
- **Child Tabs, Busy-Run Auto Delivery & Live Steering:** Auto delivery routes
  mid-turn messages to inject, redirect, queue, combine, or fork an independent
  **child tab** on its own git worktree and branch (with copy-on-write
  dependency seeding, automatic pre-merge verification, clean rebase/merge back,
  and inline merged-turn replay). Includes cross-tab read-only inspection
  (`cantrip tab read` / `cantrip tab ask`), **Start Fresh**, **Delete Message**,
  quote-reply, and **Live Tab Steering & Clean Pause** across host, CLI, Home
  protocol, and all clients.
- **Goal-Driven Autonomy Engine:** DAG **Goals** with circuit breakers,
  **Pre-Merge Gates** (`.cantrip/gate.json` with auto-fix caps), **Telemetry
  Regression Guards**, **Non-Blocking Decision Queue** (with low-risk timeout
  safety and signed Apple Watch routes), **Hardware-Aware Resource Leases**
  (shared simulator pool `cantrip sim`, heavy-build queue `cantrip build-queue`,
  hardware telemetry gates, and pinned probes), **Native Event & Threshold
  Triggers** (HMAC webhooks with untrusted payload isolation), **Multi-Item
  Handoff Batching** (`$prev` dependencies and idempotent cross-tab `onComplete`
  chaining), and the **Run Metric & Visual Diff Ledger** with side-by-side
  `imageCompare` cards across all clients.

### Security, Sandboxing & Safety

- **OS-Level Seatbelt Workspace Sandboxing:** Per-tab and per-project macOS
  `sandbox-exec` confinement (`off`, `workspace-write`,
  `workspace-write-offline`), fail-closed child-tab sandbox inheritance,
  local-model shell confinement, credential-directory denials, and
  kernel-verified Unix socket boundaries (`cantrip.sock`, `mcp-relay.sock`).
- **Unified `AgentPolicy` & `CantripHooks`:** One Mac-wide and per-project
  allow/ask/deny policy (user-level `policy.json`, never written into project
  repos) enforced consistently across all backends, paired with host-owned,
  backend-agnostic lifecycle **Cantrip Hooks** with SHA-256 hash-pinned repo
  trust and fail-closed `AgentPolicyGate` precedence.
- **Approval-Gated Action Broker & Secrets Broker:** Dedicated security domain
  (`ActionBroker`) for strictly allowlisted typed local write adapters
  (`mail_draft`, `mail_send`, `message_send`, `calendar_create`,
  `reminder_create`, `service_restart`, `safe_script`) with canonical SHA-256
  payload digest binding and explicit high-risk confirmation, plus
  Keychain-cached Bitwarden secret injection (`cantrip secret run`,
  zero-exposure runtime injection, approval-gated auto-unlock).
- **Shared MCP Hub, Relay & Code Mode:** One shared MCP server registry
  (`MCPServerHub`), host-owned OAuth refresh, Unix-socket `MCPRelay` with kernel
  peer-identity verification (`getpeereid` / `LOCAL_PEERPID`) and sandboxed
  per-tool policy checks, inline MCP App views, and sandboxed `cantrip_code`
  tool chaining.
- **Privacy Gate, Ephemeral Pairing & Hardened Install:** Safe fresh-install
  privacy defaults with **Privacy Gate** enforcement, built-in public-repo
  privacy scanning, ephemeral 5-minute single-use 256-bit QR pairing tickets
  (`POST /api/v1/pair/exchange` over HTTPS or ticket-bound forward-secret
  Direct-LAN TLS-PSK) with instant revoke/rotate and rate limiting, shell-free
  direct `ToolLocator`, and hardened atomic `install.sh`.

### Harness Engineering, Verification & UI Polish

- **Fast Tiered Verification Gates & Eval Telemetry:** Declarative
  `.cantrip/gates.json` two-tier verification (`inner_loop` + `ship_gate` +
  diff-triggered parallel specialist sign-off gates + SHA-keyed pass stamps +
  failure-only test output compaction), privacy-safe **Harness Efficiency
  Telemetry** (`harness-telemetry.jsonl`), and deterministic **Eval Scoreboard**
  across host, CLI, and clients.
- **Home Context-Bloat Reduction:** Delta-deduplicated snapshots, lazy schemas,
  MCP role scoping, retrieval gating, and superseded Home data envelope
  stripping prior to session resume.
- **Formal Methods, Fuzzing & CI Guards:** TLC-verified TLA+ protocol specs
  (`Specs/tla/DuplexVoiceLifecycle.tla`, `Specs/tla/ChildTabMergeRollout.tla`
  via `make check-formal`), deterministic shrinking state-machine fuzz tests,
  shared `docs/feature-map.json` + `Scripts/cantrip-verify` simulator/host
  verification driver, and fast `make check` guards (cross-platform parity,
  module boundaries, 2,200-line file limit, iOS 1 MB Release stack safety,
  watchOS TN3135 checks, startup mic-prompt guard, and privacy scan).
- **Turn Activity & Queue UI Redesign:** Compact **Option 1 Activity strip** and
  **Inspector Activity timeline** (`ActivityTimeline`), alongside redesigned
  summary-first **Queue UI** cards and `pauseQueue` controls across macOS,
  iOS/Duo, Web, and Windows.

---

## In Progress / Landing Soon

Actively landing across parallel branches:

- **Phase 1 — 7-Page Settings Consolidation & Settings Search:** Reorganizing
  the 10 client Settings pages into 7 clearer destinations with nested
  `Advanced` disclosures, explicit scope labels (host vs. device), progressive
  "Add another backend…" disclosure, and unified prerequisite-aware Settings
  Search across Mac Home Window, Cantrip Agent iOS/Duo, Web, and Windows — while
  keeping the 8 existing `SettingsManifest` wire page IDs backward-compatible.
- **Phase 2 — Guided Onboarding & Homebrew Cask:** A 3-step first-run onboarding
  wizard for macOS and iOS (backend setup, safety/privacy defaults, device
  pairing) alongside a **Homebrew Cask** distribution channel for macOS installs
  and updates.
- **Waiting-Tab Indicators Across All Clients:** Additive host waiting-tab state
  (`isWaiting`, `activeWaits`, `activeWaitUntil`), updated Home open-tabs
  summary, an indigo hourglass waiting indicator, and a read-only in-tab wait
  banner across macOS Launcher, Mac Home Window, iOS/Duo, Web, and Windows.
- **Compact Collapsible Automated-Wait Notices:** Rendering automated wait and
  scheduled wake-up turns as compact, collapsible notices with status/duration
  chips and expandable full log output across iOS/Duo, macOS Launcher, Home
  Window, Familiar, Web, and Windows without altering LLM prompts or
  `cantrip tab read`.

---

## Planned

1. **Council Worker Isolation in Dedicated Git Worktrees:**
   Council advisors are read-only and busy-run child tabs already isolate
   parallel work in git worktrees, but Council execution turns still run
   in-place on the live checkout (`Sources/Cantrip/Session/ChatSessionCouncil.swift`). Remaining work:
   fork the first execution turn after a chair verdict into a dedicated git
   worktree/branch (`cantrip/<slug>`), show a working-branch indicator, allow
   chair review of the implementation diff before merge/rebase back, and prune
   stale council worktrees on session close/launch (falling back to in-place for
   non-repo folders).
2. **Local Model Server Health Probes & Picker/Council Disabling:**
   Extend `BackendStatusMonitor` (which currently probes `claude`, `copilot`,
   `codex`, and `agy`) to probe configured local OpenAI-compatible `/models`
   endpoints, and consistently surface unavailable backends with inline reasons
   in both the primary backend picker and the Council seat menu.
3. **Unified MCP Surface for Native Host Tools:**
   `AgentPolicyGate`, `ActionBroker`, `MCPRelay`, and `cantrip_code` cover
   policy enforcement, typed external write actions, and shared MCP servers.
   Remaining work: optionally expose remaining Cantrip-native host capabilities
   (on-demand screen capture, overlay hints, host notifications) under a single
   schema-validated, policy-tiered MCP tool surface with uniform `RunJournal`
   audit entries.
4. **Windows Sandbox & Feature Parity Expansion:**
   Add OS-level workspace sandboxing equivalent to macOS Seatbelt and close
   remaining session/Council parity gaps in the unified Windows host
   (`Clients/CantripGatewayMac/windows/`).
5. **Broader Feature Map & Cross-Client Verification:**
   Continue expanding end-to-end simulator, host, and Windows automated
   verification coverage in `docs/feature-map.json` via `Scripts/cantrip-verify`.
6. **Distributed Control Plane Across Peer Devices (proposed, not approved):**
   Today one host runs the session engine, durable state, queue, gates and the
   client endpoint, and other devices are SSH workers
   (`Sources/Cantrip/Fleet/FleetLoadBalancer.swift`). The
   [design](docs/distributed-control-plane.md) and
   [ADR 0001](docs/adr/0001-distributed-control-plane.md) propose roles any
   device can take, a small replicated coordination kernel, session moves at
   checkpoints, one-tap device onboarding, sealed cluster secrets and rolling
   upgrades, in five phases that each ship alone. A single device stays the
   default with no added setup.

---

## Status of the Original Roadmap (September 2026)

| Original item | Status | Outcome |
|---|---|---|
| 1. Council read-only advisors + worker in a worktree | ◐ Partially shipped | Read-only advisors, execution routing, and full git-worktree isolation for **child tabs** landed; dedicated worktree isolation + chair diff review specifically for **Council worker turns** remains in **Planned #1**. |
| 2. Persist runs as append-only events (`RunJournal`) | ✓ Shipped | Fully landed across macOS and Windows with durable queue mutations, crash/restart resume-first recovery, `cantrip runs`, Activity timeline, and Run Metric Ledger. |
| 3. Copilot sessions + granular flags + startup backend health | ◐ Mostly shipped | Copilot SDK session persistence/resume, unified `AgentPolicyGate` + Seatbelt tool gating, and `BackendStatusMonitor` CLI health/sign-in/update probing all landed; local `/models` health probing and Council picker disabling remain in **Planned #2**. |
| 4. Unified sensitive-tool registry | ◐ Mostly shipped | `AgentPolicyGate`, `ActionBroker` (typed write adapters with SHA-256 payload binding), `MCPServerHub` + kernel-verified `MCPRelay`, and `cantrip_code` all landed; exposing remaining native host tools (screen capture, overlay, notifications) through one MCP surface remains in **Planned #3**. |
