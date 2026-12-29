# ✦ Cantrip

<img src="Resources/Cantrip.svg" width="128" alt="Cantrip: a pearl-violet C casting a golden spark" />

**A keyboard-first launcher and multi-agent AI harness across Mac, iPhone, iPad, Apple Watch, Windows, and the web.**

Open apps, calculate, run tasks, orchestrate Specialist Agents, build offline
interactive Spaces, or talk hands-free with full-duplex voice. Cantrip drives
Claude Code, GitHub Copilot CLI, OpenAI Codex CLI, Google Antigravity (`agy`),
any Agent Client Protocol (ACP) stdio coding CLI (such as OpenCode, Gemini CLI,
Kiro, or custom binaries), or your own OpenAI-compatible model server. Bring an
authenticated backend; provider charges and usage limits still apply.

**[User Guide](docs/README.md)** ·
[Mac setup](docs/getting-started-macos.md) ·
[Spaces & Familiar](docs/spaces-and-familiar.md) ·
[Remote control](docs/remote-control.md) ·
[Windows setup](docs/windows.md)

<p align="center">
  <img src="docs/images/cantrip-macos-home.png" width="900" alt="Cantrip Home Window on macOS showing the 3-column workspace, Specialist Agents sidebar, collapsible UI / UX Critic and Security Auditor output cards, Consolidated recommendation, and Live Inspector" />
  <br />
  <sub><strong>Cantrip Home Window (macOS)</strong> — 3-column workspace with Specialist Agents, parallel delegation, collapsible agent outputs, Consolidated synthesis, and Live Inspector</sub>
</p>

<table>
  <tr>
    <td align="center" width="33%">
      <img src="docs/images/cantrip-ios-home.png" width="240" alt="Cantrip Agent on iPhone showing collapsible Specialist Agent cards and a Consolidated recommendation" />
      <br />
      <sub><strong>Cantrip Agent (iPhone)</strong><br />Parallel delegation &amp; Consolidated replies</sub>
    </td>
    <td align="center" width="33%">
      <img src="docs/images/familiar-ios-chat.png" width="240" alt="Familiar on iPhone coordinating Travel Planner and Finance Coach into a consolidated plan with an Open Portland Weekend Space card" />
      <br />
      <sub><strong>Familiar Chat (iPhone)</strong><br />Personal orchestration &amp; one-tap Spaces</sub>
    </td>
    <td align="center" width="33%">
      <img src="docs/images/familiar-ios-today.png" width="240" alt="Familiar Today on iPhone showing Proactive Scout For You cards and pinned Spaces" />
      <br />
      <sub><strong>Familiar Today (iPhone)</strong><br />Proactive Scout (For You) &amp; pinned Spaces</sub>
    </td>
  </tr>
</table>

<table>
  <tr>
    <td align="center" width="40%">
      <img src="docs/images/cantrip-ipad-agent-creator.png" width="340" alt="AI Agent Creator on iPad showing conversational rule drafting, Shared Rule Library guardrails, scoped MCP tools, and Coding firewall toggle" />
      <br />
      <sub><strong>AI Agent Creator &amp; Shared Rule Library (iPad)</strong><br />Draft profiles, scoped tools, collaborators &amp; guardrails</sub>
    </td>
    <td align="center" width="40%">
      <img src="docs/images/familiar-ipad-space.png" width="340" alt="Interactive Portland Weekend Space running inside Familiar on iPad with budget bar, checklist, itinerary, and Mac-synced actions" />
      <br />
      <sub><strong>Interactive Spaces (iPad)</strong><br />Sandboxed offline micro-apps with live Mac sync</sub>
    </td>
    <td align="center" width="20%">
      <img src="docs/images/cantrip-watch-voice.png" width="150" alt="Cantrip Apple Watch app showing the full-screen animated Luma mascot in Speaking mode" />
      <br />
      <img src="docs/images/cantrip-watch-weather.png" width="150" alt="Cantrip Apple Watch app showing live full-duplex voice with a native Weather Surface" />
      <br />
      <sub><strong>Apple Watch</strong><br />Full-duplex mascot &amp; live Watch Surfaces</sub>
    </td>
  </tr>
</table>

## Apps

Agents run on your Mac. The phone, tablet, watch, desktop, and browser clients
connect to the same live sessions over LAN or Tailscale.

[Mac fleet routing](docs/headless.md#fleet-ssh-routing) can select a trusted Thunderbolt, Ethernet or Tailscale path for SSH jobs and transfers.

Optionally, several devices can form a [cluster](docs/cluster.md) (phase 1: device keys, adopting a device on your network with a six-digit code and approving it from your iPhone anywhere, one-tap join, a capability registry, sealed secrets, and a Linux member for a NAS that only runs non-private jobs). A tab can [run on another Mac](docs/cluster.md#run-a-tab-on-another-device) of the cluster: pick it in the tab's menu. One device stays exactly as it was.

| App | Runs on | Source |
|---|---|---|
| **Cantrip** (host + embedded Home window) | macOS 14+ (Home window: macOS 26+), Universal | [`Sources/Cantrip/`](Sources/Cantrip/) · [`Clients/CantripGatewayMac/`](Clients/CantripGatewayMac/) |
| **Cantrip Agent** | iPhone, iPhone Duo, iPad (iOS 26+), Apple Watch | [`Clients/CantripIOS/`](Clients/CantripIOS/) |
| **Familiar** | iPhone, iPhone Duo, iPad (iOS 26+) | [`Clients/CantripFamiliar/`](Clients/CantripFamiliar/) |
| **Cantrip for Windows** (unified local host + remote client) | Windows 10/11 x64 | [`Clients/CantripGatewayMac/windows/`](Clients/CantripGatewayMac/windows/) |
| **Browser remote** | Any modern browser | Served by Mac or Windows host |

- **Cantrip** embeds the native 3-column **Home Window** (`CantripHomeWindow.bundle`,
  built from `Clients/CantripGatewayMac/` sharing `Clients/CantripIOS` Swift code)
  directly inside `Cantrip.app` on macOS 26+. It connects to your local Mac with
  no pairing and can also pair with and switch between remote Macs from the
  sidebar — replacing the retired standalone `Cantrip Gateway Mac.app` DMG. See
  [Use the Home window instead of the panel](docs/everyday-tasks.md#use-the-home-window-instead-of-the-panel).
- **Cantrip Agent** (formerly AgentGateway) is the native developer & workspace
  client for iPhone, iPad, unfolded iPhone Duo (adaptive rail + sidebar), and
  Apple Watch (hands-free full-duplex voice + Watch Surfaces).
- **Familiar** is the dedicated personal companion app (`Chat`, `Today`,
  `Spaces`) built on the same Mac host, with proactive `For You` cards,
  interactive Spaces, and strict separation from coding tabs.
- **Windows:** **Cantrip for Windows** (`Clients/CantripGatewayMac/windows/`)
  unifies full local Windows hosting (multi-tab sessions, durable JSONL run
  journals, Claude Code / Copilot ACP / Codex app-server / Antigravity / Private
  Local backends, persistent PowerShell terminal, Agent Policy & Cantrip Hooks,
  Autonomy Goals/Decisions/Leases, Home scheduler & Artifacts, Memory, MCP,
  Skills, Git worktree child tabs + Pre-Merge Gates, encrypted LAN TLS-PSK &
  Tailscale HTTPS remote pairing, `Alt+Space` global shortcut, System Tray,
  verified in-app updates, and local `cantrip` CLI) with full remote client
  access to paired Macs or other Windows hosts. See [Windows setup](docs/windows.md)
  and [macOS version support](docs/updating-and-troubleshooting.md#macos-26-and-27-support).

## Features (macOS & Harness)

The [paired coding pilot](Scripts/coding-pilot/README.md) measures standalone
Codex against Cantrip's gated Codex execution on 20 synthetic repositories.
It is separate from `cantrip eval run` and the historical `--suite coding`
manifest. Live trials require explicit subscription opt-in.

**[Adaptive prompts](docs/prompt-efficiency.md)** are experimental and off by default.
Use **Settings → Models → Prompt efficiency** on iOS or Mac, or the switch
below **Backend** in the legacy Mac panel. All clients use the same Mac
preference without changing the selected model. `cantrip telemetry prompts --days 7` compares
measured cache reuse, latency and uncached input per verified outcome by
backend, version, effort, task, profile, tab kind and Home optimization settings.

**[Scoped agent context](docs/prompt-efficiency.md#scoped-agent-context)** is a separate,
off-by-default Mac host experiment. It uses private owner bindings, a compact
Home directory, and verified project lessons without rewriting native skill links.

`python3 -B Scripts/prompt-efficiency.py --home` compares the original Home
inputs, selective context, tool previews and both together without calling
a model. These [independent experiments](docs/prompt-efficiency.md#home-input-experiments)
are off by default, even when Adaptive Prompts is on. The turn report distinguishes
the requested settings from sections actually reused and status previews generated.

Opt-in **Smart tier routing** reserves automatic Fast downgrades for simple
lookups. Copilot prefers GPT-6.3 Astra for status reviews, comparisons and
ambiguous follow-ups when eligible. `python3 -B Scripts/prompt-efficiency.py
--correctness` runs the [matched offline checks](docs/prompt-efficiency.md#matched-correctness-replay)
without sending requests to a model.

`cantrip telemetry turns --days 2 --json` prints local, pseudonymous turns and
consults; `telemetry summary` and the Mac **Efficiency & Evals** panel show
per-lane p50/p95 and sample counts. Legacy rows have no verification outcome.
Queue delay precedes wall time. Preparation ends at backend dispatch. First
token includes streamed reasoning. Backend elapsed includes concurrent tools
(counted once) and explicit waits (subtracted from tool time); generation is
the remaining time after first token, **not** measured server compute. Repair
time overlaps these phases. Missing metrics are not zero. Run success, backend
completion and independent acceptance are separate; legacy `costPerSolvedTurnUSD`
is cost per successful run. Handoffs count distinct recorded runs, not bubbles
or send-backs. Later decisions supersede earlier snapshots by anonymous ID.

Main coding tabs can opt into `"acceptanceScript":"scripts/accept"` alongside
`"runOnMainTab":true` in the committed `.cantrip/gate.json`. After the regular
gate passes, this independently committed executable runs within the same
policy, sandbox and remaining deadline. Emit **one JSON object** (≤8 KiB).
Exit 0 with positive `behavior` and `boundary` check counts for features;
for fixes, `reproduced` and `regression` must identify the same failing-before,
passing-after test. UI also requires `render:{frames,assertions}`; performance
requires `performance:{before,after,target,lowerIsBetter,baselineWorkload,
candidateWorkload,samples}` with matching workloads and improvement meeting
the target. Deployment needs `deployment:{expected,running}` from the live
service. Only include evidence actually checked by the script. A successful
build alone is not acceptance. Exit 1 with e.g. `{"failed":"boundary"}` for
an actionable failure; missing proof, unavailable checks and timeouts are
not automatic repair prompts. Existing auto-fix opt-in and two-turn cap apply.
Only proof categories and counts enter telemetry, never script output.

### Specialist Agents & Orchestration

- **Specialist Agents & Shared Rule Library:** create named domain specialists
  (personal or coding) with dedicated expertise, scoped MCP tools, collaborator
  links, owned Spaces and Tasks, per-agent model tier, and privacy mode
  (`cloudAllowed` or `localOnly`). Draft and refine agents conversationally in
  the **AI Agent Creator** or directly from chat (`cantrip-agent` /
  `cantrip-rule` blocks), backed by a reusable **Shared Rule Library** of
  guidance and deterministic guardrails.
- **Parallel delegation, consolidation & collapsible outputs:** Cantrip Home and
  Familiar delegate to one or more Specialist Agents in parallel, render
  collapsible `Working` / `Complete` cards with live timers and a full
  formatted Markdown reader modal across every client, and automatically
  synthesize multi-agent reports into a single **`Consolidated`**
  recommendation (keeping `localOnly` reports fail-closed and strictly out of
  cloud context and notification previews).
- **Personal / coding firewall:** personal specialists and Familiar stay
  isolated from coding projects and arbitrary shell access, restricted to an
  exact-path read/exec allowlist; coding specialists stay scoped to development
  workspaces and read-only pipeline-gate consults.
- **Cantrip Home:** one permanent orchestration conversation that answers
  questions, routes project work to the right tab or opens a new one, and runs
  scheduled (interval, weekday, or monthly) tasks, trackers, and incident
  investigations. Files collect in **Artifacts**, and Cantrip Agent's **Builds**
  section surfaces your over-the-air install page. [Cantrip Home](docs/cantrip-home.md)

### Sessions, Child Tabs & Background Execution

- **Live replies:** The Mac, browser, Cantrip Agent and Familiar show the first text
  immediately, then smooth uneven bursts in the active reply. Finishing or stopping
  a reply skips the animation. Reduce Motion disables pacing.
- **AI workspace & crash recovery:** streaming answers, image/video/file
  attachments, quote-reply to any message, and renameable, lockable, grouped
  session tabs, each with its own terminal. Runs survive crashes and relaunches;
  interrupted runs pause on **Continue** with queued prompts preserved;
  **Start Fresh** clears a stuck tab's model context while keeping history;
  **Delete Message** removes a prompt and reply everywhere, model context
  included. [Sessions](docs/sessions-and-council.md)
- **Busy-run Auto delivery & child tabs:** Auto reads incoming messages while a
  tab is working and injects context, redirects, queues, combines follow-ups, or
  forks an independent **child tab** on its own git worktree and branch (with
  copy-on-write dependency seeding). Child tabs run pre-merge verification
  checks, merge back cleanly when the parent is idle (replaying merged turns
  inline in the parent transcript), and ask on conflicts. While a merge's
  gates run, the child and its parent list under Active as **Checks
  running** on every client, and a retry shows that instead of its last
  failure. Queue, Redirect,
  Inject, and **Send now** stay one tap away. Finished children that push to
  one branch ship as a **release train**: verified together, built once,
  pushed in one fast-forward and installed once no **deploy hold** (a
  measurement, a benchmark, a sweep) is active.
  [Child tabs](docs/sessions-and-council.md#child-tabs)
- **Cross-tab inspection (`tab read` / `tab ask`):** parents see live child
  status, and models or Home can inspect any non-private tab on demand or ask it
  a question via a temporary read-only copy that answers without interrupting
  the live tab (protected by a two-tier 5-minute inactivity / 15-minute total
  watchdog). Type `@` to target a tab or Specialist Agent.
  [Look into other tabs](docs/sessions-and-council.md#look-into-other-tabs)
- **Background engine, Upcoming & waiters:** a headless background engine keeps
  tabs, Home, scheduled tasks, watchers, and paired devices running even when
  the Cantrip window quits or updates. Every client tracks active runs in
  **Background** (with **Stop**) and scheduled deferred turns/waiters in
  **Upcoming**. [Background engine](docs/headless.md#keep-agents-running-when-cantrip-quits)

### Familiar, Interactive Spaces & Proactive Scout

- **Interactive Spaces (`cantrip-space`):** agents author and live hot-reload
  self-contained HTML/CSS/JS micro-apps (trip hubs, release boards, checklists,
  budget trackers) that execute offline under a strict zero-egress CSP
  (`cantrip-space://`) with a typed `window.cantrip` state/action bridge and
  native confirmation dialogs, adapting automatically across iPhone, folded and
  unfolded iPhone Duo, iPad, and Mac. [Spaces & Familiar](docs/spaces-and-familiar.md)
- **Proactive Scout (`For You`) & Views:** scheduled scouts generate timely,
  dismissible **For You** cards in Familiar's **Today** feed (opening a Space or
  launching a follow-up turn), alongside live-updating Home **Views** for status
  boards. [Views](docs/views.md)

### Full-Duplex Voice, Apple Watch & Custom Mascots

- **Full-duplex dual-brain voice:** low-latency streaming voice with barge-in
  across iPhone, iPhone Duo, Familiar, and Apple Watch — combining an optional
  local Speech I/O worker (VAD, STT, and streaming TTS) with a fast
  conversational brain and full tool-capable background brain. In Familiar the
  screen shows what you asked for: recipe steps, the forecast, live timers, or
  an Uber Eats menu and cart.
- **Apple Watch companion & Watch Surfaces:** full-screen animated mascot face
  (`Idle`, `Listening`, `Thinking`, `Speaking`), Always-On OLED pendant mode,
  optional Watch GPS forwarding, and native **Watch Surfaces** (weather, timers,
  status cards) pushed live during voice conversations.
- **AI-designed mascots:** generate custom 6-state animated SVG mascot packs
  from a prompt (or import an image) and sync your mascot identity across Mac,
  iOS, Familiar, and Apple Watch with `cantrip mascot`.

### Launcher, Cards, Backends & Shared Resources

- **[Connectors](docs/extensions-and-skills.md#connect-an-app):** find apps, review access and
  choose accounts on Mac, iPhone, Duo or the browser Remote. The Mac keeps sign-ins in
  Keychain and searches connected apps locally. Only two discovery and invocation tools
  are advertised, regardless of how many accounts you connect through the directory.
- **Launcher & 3-column Home Window:** press `⌥Space` to open apps, search
  Spotlight, calculate, convert units, and run shell commands, or work inside
  the native 3-column **Home Window** with collapsible sections, Specialist
  Agents, and a **Live / Spaces / Terminal** Inspector.
  [Everyday tasks](docs/everyday-tasks.md)
- **Rich cards & live build cards:** structured cards for weather (Open-Meteo),
  interactive places/maps, links, menus/orders (with thumbnails and Copy Image),
  and one live elapsed/ETA card per build, test, or transfer across every
  client. [Cards](docs/cards.md)
- **Backends, generic ACP, dynamic Model Tiers & Private Local:** switch seamlessly between
  Claude Code, GitHub Copilot CLI, OpenAI Codex CLI, Google Antigravity (`agy`),
  any generic **Agent Client Protocol (ACP)** JSON-RPC 2.0 stdio coding CLI
  (OpenCode, Gemini CLI, Kiro, or custom profiles with full policy, Seatbelt
  sandbox, approval cards, streaming, session resume, and mid-chat switching),
  and local Ollama / OpenAI-compatible servers (`oMLX`, `LM Studio`,
  `mlx-serve`) with dynamic **Fast / Standard / Deep** tiers, a strict
  **Private Local** tab (no tools, no cloud fallback), and an OpenAI-compatible
  local API (`127.0.0.1:11439/v1`) with per-app usage tracking.
  [Backends](docs/backends.md)
- **Code mode, shared MCP/skills/secrets & Privacy Gate:** sandboxed
  `cantrip_code` tool chaining ([Code mode](docs/code-mode.md)); one shared
  library of MCP servers (with inline MCP App views), skills, folder rules,
  per-project toolchains (`cantrip env`), and Keychain-cached Bitwarden secrets
  (`cantrip secret`); editable Markdown memory vault with local search index,
  multi-model **Council** mode, opt-in `@muse` integration ([Muse](docs/muse.md)),
  and a **Privacy Gate** that holds sensitive personal data before cloud
  routing. [Privacy and memory](docs/privacy-and-memory.md)
- **Remote control & View Mac:** control sessions over LAN (TLS-PSK) or
  Tailscale with push alerts, Face ID/Touch ID approvals, attachments, unified
  Mac settings pages, full-screen interactive **View Mac**, and headless Mac
  hosting. [Remote control](docs/remote-control.md) · [Headless host](docs/headless.md)
- **Background windows (off by default):** agents use Mac apps in windows of their
  own while you keep your screen, pointer and keyboard; watch, bring forward or
  stop each one from any paired device. [Background windows](docs/agent-windows.md)
- **Shared Mac resources:** pooled simulator leasing (`cantrip sim`) and a
  heavy-build queue (`cantrip build-queue`) coordinate `xcodebuild` / `swift`
  builds across tabs, child tabs, and self-hosted CI runners.
  [Shared simulators](docs/updating-and-troubleshooting.md#shared-simulators) ·
  [Heavy builds take turns](docs/updating-and-troubleshooting.md#heavy-builds-take-turns)

Capabilities depend on the backend. The Local Model backend does not receive
attachments or screen captures. The macOS Copilot adapter supports Copilot CLI
1.0.113's SDK and earlier SDK interfaces; see [backend setup](docs/backends.md)
if a CLI upgrade triggers a compatibility error.

## Quick start

On macOS, install Xcode Command Line Tools and
[set up one AI backend](docs/backends.md). Then either download
**Cantrip-X.Y.Z.dmg** from the [latest release](https://github.com/FlyingViet/cantrip/releases/latest),
open it and drag Cantrip to Applications (signed with Developer ID, notarized,
updates itself from releases; **Install Command-Line Tool** in Settings ›
About & Updates adds the `cantrip` command), or build it from source:

```sh
mkdir -p ~/Coding
git clone https://github.com/FlyingViet/cantrip.git ~/Coding/Cantrip
cd ~/Coding/Cantrip
./install.sh
```

The installer runs the [verification gate](Verification/README.md), then builds
and signs `Cantrip.app`, installs the `cantrip` CLI and opens the app (a
signing-certificate password dialog may appear). The gate needs Xcode (for
`swift test`) and Java (for the TLA+ model checker); without them the install
stops and says so, and `CANTRIP_VERIFY_OVERRIDE="why" ./install.sh` builds
anyway and logs the reason. Keep the
checkout; updates rebuild from it. Press **Option+Space**, choose a
**Backend** in Settings › Models (the gear), then type a question and press **Return**.
See [Mac setup](docs/getting-started-macos.md) or the
[update guide](docs/updating-and-troubleshooting.md).

On Windows, follow [Windows setup](docs/windows.md) and open Cantrip with
**Alt+Space** (or **Ctrl+Space** if that is taken).

## Command line (macOS)

| Command | What it does | Details |
|---|---|---|
| `cantrip "question"` | Ask the active backend (pipe input: `cat log \| cantrip "why?"`) | [Ask from Terminal](docs/everyday-tasks.md#ask-cantrip-from-terminal) |
| `cantrip --backend NAME "question"` | Ask a specific backend (`claude`, `copilot`, `codex`, `agy` or `local`), e.g. `< changes.diff` | [Ask from Terminal](docs/everyday-tasks.md#ask-cantrip-from-terminal) |
| `cantrip cluster status` / `approve` / `cordon` / `drain` / `remove` | See and manage the optional cluster of devices (one device prints that it holds every role) | [Cluster](docs/cluster.md) |
| `cantrip runs [session-or-run-id]` | List recent runs, or show one session's or run's events | [Recover after a crash](docs/sessions-and-council.md#recover-after-a-crash-or-interruption) |
| `cantrip tab list` / `read ID` / `ask ID "question"` | List tabs with their child tabs, read a tab's recent turns (read-only), or ask a tab via a temporary read-only copy (`--steer` steers a child; `--wait` defaults to 900 s with a 5-minute inactivity watchdog); `tab notes ID` says whether steering notes were read | [Look into other tabs](docs/sessions-and-council.md#look-into-other-tabs) |
| `cantrip handoffs [--days N] [--json] [--notes \| --no-notes]` / `fork HANDOFF_ID` | See where Home handoffs went (titles, states, Done when notes in `--json`, and met, failed, waiting and unchecked counts), or immediately fork a queued handoff into a child tab | [See where handoffs went](docs/sessions-and-council.md#see-where-handoffs-went) |
| `cantrip schedule add` / `wait` / `describe` / `list` / `cancel` / `resume` | Schedule deferred tab messages (`--at`, `--when-home-quiet`) or register background waiters and recurring jobs in Home's **Upcoming** list | [Upcoming](docs/cantrip-home.md#upcoming) |
| `cantrip mascot list` / `name` / `use` / `generate` / `import` / `install` / `delete` | Manage host-synced mascot identity, AI-designed 6-state SVG mascot packs, and custom image imports for Cantrip, Familiar, and Apple Watch | [Personal mascot](docs/cantrip-home.md#personal-mascot) |
| `cantrip privacy report [--days N]` / `test ["<text>"] [--task <id>]` | Summarize where the Privacy Gate routed (or would route) Home chat and Home tasks, test its classifier, or see how a request you write would be routed (nothing is logged) | [Privacy Gate](docs/privacy-and-memory.md#decide-where-home-requests-run-privacy-gate) |
| `cantrip muse status` / `feeds` / `log [N]` | Muse's login state, its feeds, and what Cantrip sent to and read from it (read-only, never message text) | [Muse](docs/muse.md#commands) |
| `cantrip daemon start` | Run Cantrip in the background now and at every login (no windows) | [Headless](docs/headless.md#commands) |
| `cantrip daemon stop` | Stop it and don't start it at login | [Headless](docs/headless.md#commands) |
| `cantrip daemon restart` | Restart it (installs a staged update) | [Headless](docs/headless.md#commands) |
| `cantrip daemon run` | Run in this terminal (for tmux, screen or containers) | [Headless](docs/headless.md#commands) |
| `cantrip daemon logs [-f]` | Show the host log | [Headless](docs/headless.md#commands) |
| `cantrip status [--json]` | Is Cantrip running, and is Remote reachable? | [Headless](docs/headless.md#commands) |
| `cantrip pair [options]` | Show a QR code and details to pair Cantrip Agent or Gateway. Options: `--url URL`, `--direct [HOST:PORT]`, `--name NAME`, `--rotate` (new token; devices pair again), `--no-qr` or `--json` | [Pair a device](docs/headless.md#pair-a-device) |
| `cantrip config` | List settings | [Headless](docs/headless.md#commands) |
| `cantrip config get KEY` | Show one setting | [Headless](docs/headless.md#commands) |
| `cantrip config set KEY VALUE [KEY VALUE ...]` | Change one or more settings | [Headless](docs/headless.md#commands) |
| `cantrip doctor` | Check the host, Remote, backends and Tailscale | [Headless](docs/headless.md#commands) |
| `cantrip delete --list FILE` | Check a list of full paths and print the command that deletes them; an agent's asks first, with the whole list on one card | [Set what agents may do](docs/privacy-and-memory.md#set-what-agents-may-do) |
| `cantrip cleanup [--dry-run] [--list] [--simulators] [--json]` | Remove unused agent sessions, worktrees, simulators and build caches now, and show package cache sizes (Cantrip also does this daily) | [Free up disk space](docs/updating-and-troubleshooting.md#free-up-disk-space) |
| `cantrip seed-worktree PATH [--from CHECKOUT]` | Clone another checkout's installed `node_modules`, `Pods` and `.spm` into a new worktree, copy-on-write | [New worktrees reuse installed packages](docs/updating-and-troubleshooting.md#new-worktrees-reuse-installed-packages) |
| `cantrip mcp` / `migrate [--apply]` / `connect NAME` / `approve NAME` / `enable` / `disable NAME [--backend B \| --tab ID]` / `restore` / `bitwarden-auth [set\|clear\|status]` | Share MCP servers and their sign-ins with every backend, sign in to remote ones (approve from any client), and manage Keychain-backed Bitwarden MCP auto-unlock | [Share MCP servers](docs/extensions-and-skills.md#share-mcp-servers-with-every-backend) |
| `cantrip skills` / `add PATH [--move]` / `edit NAME` / `enable` / `disable NAME` / `sync` / `check` | One skills library linked for every backend: which backends see each skill, problems, credentials refused | [Share skills](docs/extensions-and-skills.md#share-skills-and-rules-with-every-backend) |
| `cantrip instructions [list [DIR]]` / `edit FOLDER [--mirror PATH]` / `check` | Rules for everything under a folder, given to every backend; drift in repositories' AGENTS.md and CLAUDE.md files | [Share skills](docs/extensions-and-skills.md#share-skills-and-rules-with-every-backend) |
| `cantrip secret list` / `sync` / `run NAME… -- COMMAND` / `import FOLDER [--apply]` / `verify FOLDER` | Secrets from a Bitwarden folder, cached in the Keychain and handed to commands by name with their values masked in output | [Hand secrets to scripts](docs/privacy-and-memory.md#hand-secrets-to-scripts-jobs-and-mcp-servers) |
| `cantrip env [list]` / `show [FOLDER]` / `set NAME …` / `run [--dir F] -- CMD` / `hook install` | Per-project environment profiles: the Xcode, Node, PATH and variables every backend, child tab and `!` command in a project gets | [Project toolchains](docs/backends.md#give-each-project-the-same-toolchain-on-every-backend) |
| `cantrip api [--json]` / `api key new` / `api key clear` | Cantrip's OpenAI-compatible API for apps on this Mac: status, calls per consumer and the proxy key | [OpenAI-compatible API](docs/backends.md#serve-your-backends-to-other-apps-openai-compatible-api) |
| `cantrip sim acquire --device NAME [--os VERSION] [--exact] [--wait SECONDS]` / `release` / `list` / `adopt UDID` / `tidy` | Lease a shared simulator to a tab (one iPhone for every iPhone request, a Duo per iOS version, at most 2 running at once) and give it back | [Shared simulators](docs/updating-and-troubleshooting.md#shared-simulators) |
| `cantrip build-queue` / `run [--tool NAME] -- COMMAND` | Builds running and waiting for a slot while heavy builds take turns, and other long jobs on the Mac, or run any command in a slot | [Heavy builds take turns](docs/updating-and-troubleshooting.md#heavy-builds-take-turns) |
| `cantrip weather [PLACE] [--json]` | The forecast a reply's weather card shows (default: the Mac's location) | [Weather cards](docs/remote-control.md#weather-cards) |
| `cantrip help` | Show the usage of these host commands (`cantrip --help` shows the ask and `runs` examples) | [Headless](docs/headless.md#commands) |

## Permissions and privacy

**Act on my behalf** is off by default. Keep it off, with Claude
**Permissions** at **Safe** and Copilot **Allow all tools** off, until you
trust the setup; explicit shell commands still run on their own. Either way,
one [agent policy](docs/privacy-and-memory.md#set-what-agents-may-do) of allow,
ask and deny rules applies to every tab and backend, checked on the Mac before
each tool call. A push rule can scan the outgoing commits for private details:
a clean scan lets the push run, and a finding stops it for your approval. Memory,
document search, calendar and location context are **on** by default (subject
to macOS permissions); screen context and Remote hosting are off. Private mode
stops Cantrip saving the conversation, but not tool writes, image caches or
provider logging.

Read [permissions, privacy, and memory](docs/privacy-and-memory.md), and for
the phone apps, [approvals and secure input](docs/remote-control.md#remote-approvals-and-secure-input),
[push setup](docs/remote-control.md#cantrip-agent-completion-notifications) and
[View Mac](docs/remote-control.md#mac-attention-view-mac-and-face-id).

## Development & Verification

| Component | Build / test |
|---|---|
| Mac host ([`Sources/Cantrip/`](Sources/Cantrip/)) | From the repo root: `make build`, `make test`, `make check`, `make check-formal` (TLA+ protocol models) |
| Cantrip Agent ([`Clients/CantripIOS/`](Clients/CantripIOS/)) | XcodeGen iOS & watchOS project; see its README |
| Familiar ([`Clients/CantripFamiliar/`](Clients/CantripFamiliar/)) | XcodeGen iOS personal companion project sharing `Clients/CantripIOS` |
| Cantrip Home Window (macOS) ([`Clients/CantripGatewayMac/`](Clients/CantripGatewayMac/)) | Built into `Cantrip.app` via `make home-window` / `make app`; run unit tests from its folder with `make test` |
| Cantrip for Windows ([`Clients/CantripGatewayMac/windows/`](Clients/CantripGatewayMac/windows/)) | From `Clients/CantripGatewayMac/windows/`: `npm ci`, then `npm run typecheck`, `npm test`, `npm run build` |
| Verification gate ([`Verification/`](Verification/README.md)) | `Scripts/verify-gate` checks the real code against the TLA+ protocol specs, runs every obligation in the bug ledger and stamps a pass to a source fingerprint; `make app`, `./install.sh` and `cantrip restart` need that stamp |
| Feature-mapped QA ([`docs/feature-map.json`](docs/feature-map.json)) | `make verify` / `Scripts/cantrip-verify` runs targeted host, client, simulator, Windows, and iOS Release launch checks for changed files |

See the [plugin reference](PLUGINS.md), [backend onboarding guide](BACKEND-ONBOARDING.md),
[Windows setup](docs/windows.md) and [app artwork](Resources/README.md).
