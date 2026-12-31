[User Guide](README.md) / Windows

# Install and use Cantrip on Windows

**You need:** Windows 10/11 x64 and either a local CLI backend (Claude Code,
GitHub Copilot CLI, Codex CLI, Antigravity, or a local Ollama/OpenAI-compatible
model server) or a paired remote Mac/Windows Cantrip host. Building from source
requires Node.js 24+.

**Cantrip for Windows** (`Clients/CantripGatewayMac/windows/`) is one unified
desktop app combining a **full local Cantrip Host** ("This PC") and a **remote
client** for paired Macs or other Windows hosts, replacing the retired legacy
`windows/` launcher and standalone `Cantrip Gateway` packaging. Existing
DPAPI-encrypted pairings and host config in `%APPDATA%\Cantrip Gateway\` migrate
automatically into `%APPDATA%\Cantrip\` on first launch.

## Install a release

1. Open [Cantrip Releases](https://github.com/FlyingViet/cantrip/releases).
2. Download `Cantrip-Setup-<version>-x64.exe` from the newest **Cantrip for
   Windows** release (tagged `windows-v<version>`; `v<version>` releases are
   the macOS app).
3. Run the installer and open **Cantrip**.
4. Press **Alt+Space** (or click the tray icon) to toggle the window from
   anywhere on Windows.
5. Use the bottom-left **Host Switcher** in the sidebar to choose **This PC**
   (local Windows host) or pair/switch to a remote Mac or Windows host.

Locally built/unsigned installers may show a SmartScreen warning. Verify the
download's source and SHA-256 before running; do not disable Windows security
protections globally.

## Run from source instead

Install Git and Node.js 24+, then run in PowerShell:

```powershell
git clone https://github.com/FlyingViet/cantrip.git
cd cantrip\Clients\CantripGatewayMac\windows
npm ci
npm run start
```

## Host Cantrip from Windows and pair remote devices

Cantrip runs an embedded local host automatically (`http://127.0.0.1:8765`,
tokens encrypted with Windows DPAPI). To reach your Windows PC from **Cantrip
Agent on iPhone/iPad**, **Cantrip Home Window on macOS**, or another PC:

1. Switch to **This PC** and open **Settings → Host & Pairing**.
2. Turn on **Allow remote connections**.
   - Direct LAN access starts an encrypted **TLS-PSK** listener
     (`ECDHE-PSK-CHACHA20-POLY1305`, identity `cantrip-remote-v1`) interoperable
     with Apple and Windows clients.
   - Click **Configure Tailscale Serve** for away-from-home HTTPS access.
3. Click **Show Pairing Link & QR** (or run `cantrip pair` from the CLI) and
   scan the QR code in Cantrip Agent or paste the `cantripagent://pair?...` link.
4. Keep **Keep hosting in system tray when window closes** enabled so closing
   the window leaves active runs and remote pairing alive in the system tray.

## Pair with a remote Mac or Fallback HTTPS tunnel

1. Open **Settings → Connection** and paste a `cantripagent://pair?...` link or
   enter the host's direct LAN address, Tailscale HTTPS URL, and optional
   **Fallback Remote URL** (HTTPS-only) with optional DPAPI-encrypted
   **Cloudflare Access Service Token** (`CF-Access-Client-Id` /
   `CF-Access-Client-Secret`).
2. Cantrip tries **Direct LAN (TLS-PSK) → Primary HTTPS → Fallback HTTPS** in
   order and automatically promotes back when a faster route returns.
3. Update a server's Fallback Remote URL or Access token in place without
   unpairing via the link button on its row in **Settings → Connection**.

## Command line (`cantrip`)

Installed copies include `resources\bin\cantrip.cmd` (or run
`Cantrip.exe --cli <command>`), talking over a per-launch user-scoped local
Named Pipe (never storing pairing tokens in plaintext):

- `cantrip status [--json]` — host version, ports, backend, active tabs
- `cantrip pair [--no-qr] [--json]` — `cantripagent://pair` link + terminal QR
- `cantrip hooks [list|enable|disable|logs]` — inspect/toggle Cantrip Hooks
- `cantrip goal [list|pause|resume|cancel] [id]` — manage Autonomy Goals
- `cantrip lease [list|release] [id]` — inspect/release Resource Leases
- `cantrip tab [list|new]` — list or create tabs
- `cantrip config [list|get KEY|set KEY VALUE]` — view or update host config
- `cantrip cluster [status|join|leave|approve|cordon|drain|remove|...]` — the optional cluster ([docs/cluster.md](cluster.md)), with the same kernel schema, Devices page, Settings scopes, `?device=` and signed settings as the Mac. The Windows app has a key of its own in a cluster and [follows a takeover](cluster.md#paired-devices) without pairing again. The device key is in Windows Credential Manager (a key file from an earlier build moves in once), and approving in the app asks for Windows Hello. Adopting a device at home has no command: use Settings › Devices, with both devices on the same network ([how](cluster.md#at-home-adopt-it)). A paired iPhone or iPad does it from any network and can show this PC's code; the Windows client can't get the code. A Mac's action card says in place why an Approve from Windows didn't go through and can ask on that Mac's screen; the Windows host has no action cards. Everything that waits for you on a Mac (questions, permission asks, open cards, child tabs, handoffs) is first in the Inspector's Live pane from every tab; a Windows host doesn't list its own yet. A new card shows a Windows notification that opens it (while the app runs and its window isn't minimized). The Windows client shows where a tab runs and has **Runs On…** in its menu ([how](cluster.md#run-a-tab-on-another-device)); a Windows host takes no tabs from other devices and has no automatic choice of a device for new tabs. It keeps the cluster's [services](cluster.md#services-that-follow-health) registry and shows each service's page, but runs none: they run on Macs. It can keep a copy of the cluster and take over, or be the main device with a standby, with the same `cantrip cluster standby`, `promote` and `snapshot` commands ([how](cluster.md#keep-a-standby)), or from its Devices page or [the owner's paired iPhone](cluster.md#keep-a-standby) while the main device is gone; being no place for tabs, it keeps the records only. It can also be one of three or five [voters](cluster.md#let-the-devices-choose-the-next-main-device-themselves), with the same `cantrip cluster voters` commands; the installer carries the store (`cantrip-store.exe`), which runs only then, and Windows Firewall may ask once to let it through. It shows a device that stopped reporting with its last report and [tells you once per outage](cluster.md#paired-devices), with a Windows notification and on the paired iPhone. It shows every device's version, but takes no part in a [cluster upgrade](cluster.md#upgrade-every-device): update it with its installer. Differences from the Mac: the agent policy is shared only between Windows PCs, because the two hosts' rules can't express each other; shared tool servers that need options or a credential show a "Needs you" step instead of being installed, and tool servers that run on a Mac main device ([how](cluster.md#tool-servers-there)) can't be called from a PC yet; a PC keeps no copy of [Home's conversation, tasks and memory](cluster.md#homes-data-on-every-main-device) and makes none as the main device; nor does a PC serve its own to other devices or share one process between its tabs

## What is and is not available

| Available on Windows | macOS-only / OS-specific |
|---|---|
| Full local hosting ("This PC") + remote Mac/PC switching | Apple Watch P-256 companion & Watch Surfaces |
| Claude Code, Copilot ACP, Codex `app-server`, Antigravity, Local & Private Local (Ollama + OpenAI-compatible) | macOS Keychain / Face ID / Screen Recording View Mac |
| Watching, showing and stopping a connected Mac's [background windows](agent-windows.md) | Agents using this PC's own apps in background windows: Windows can't run them beside you in the same session |
| Persistent tabs, sections, durable JSONL RunJournal, Continue-after-backend-switch, idempotent sends | Xcode / iOS simulator pool (`cantrip sim`) |
| Context checkpoints for long Claude Code and Codex turns (same shared contract and fixtures as the Mac; `CANTRIP_CONTEXT_CHECKPOINTS=0` turns them off), each shown as a collapsed **Checkpoint, part N** row that opens to the whole text | Context checkpoints on Copilot and Antigravity (no mid-turn input or tool-result channel on this host) and the generic ACP backend |
| Why a turn ended (**Usage limit reached**, **Timed out**, …) shown under a message from a connected Mac | The same reason for turns this PC runs itself: its own backend adapters send only the error text |
| Agent Policy Gate, host-owned Cantrip Hooks (composite repo script SHA-256 pinning), live approvals | macOS Spotlight app/file index |
| Persistent PowerShell terminal, file/image uploads, Git worktree child tabs + `.cantrip/gate.json` Pre-Merge Gates (the child and its parent show **Checks running** under Active while the gate and merge run; a retry replaces the last failure at once) | Studio duplex voice worker (Windows uses local WebAssembly STT + Web Speech TTS), and the displays beside a voice call (Familiar only for now: Cantrip Agent and the Mac window show the same answers and maps in chat) |
| Steer a working tab: the note is saved at the front of the queue and runs as its next turn, so a context checkpoint can't lose it; the answer says it isn't read yet and gives its ID | Putting a note into the running turn, and `cantrip tab notes` with what became of each note |
| A tab's queue runs when its turn ends, unless it's paused or waits for Continue; there are no waits to hold it | `cantrip schedule wait`, the queue it holds for dependent work, the 30-minute limit on that hold, keeping a child tab or a Home handoff open for a wait it started, and moving a closed tab's steps to its parent (scheduled items here run in Home, not in a tab) |
| Home Tasks + 30s scheduler, Upcoming, Artifacts streaming, Views, Autonomy Goals/Decisions/Leases | Letting a project tab publish Spaces (`cantrip space`), the list of tabs that may, and a Space's history. A background run that ends without a reply is failed on both hosts ("The run ended with no reply."); only the Mac tries it once more first, on the next fallback backend, because this host's Usage Fallback chain is a stored setting that nothing runs yet |
| Tells the owner when a cluster device goes quiet, while this PC is the main device | Watching the main device as a member and alerting in its place ([a Mac does](cluster.md#paired-devices)), and telling the Mac that watches it before a planned restart |
| Read-only Cantrip Memory vault, shared MCP Servers, Skills library, GitHub Builds, Usage Fallback chain | Usage-limit tracking on this host: it reports no limits (`limited` and `limitedModels` stay empty), so neither whole-backend nor per-model limits (a Fable refusal leaving Opus running) skip a backup before sending. As a remote client of a Mac it shows the Mac's per-model limits. |
| Encrypted LAN TLS-PSK + Tailscale Serve HTTPS + Fallback HTTPS + Cloudflare Access tokens | |
| Starts at sign-in; after a lost sign-in session it's back at the next one | The optional job that [restarts a Mac whose login session was lost](headless.md#a-lost-login-session) |
| The list of shared MCP servers, with whether each signs in with OAuth. As a remote client of a Mac: its sign-in states, Connect and approval | Signing in to an MCP server on this PC, so also refreshing sign-ins, replacing one the keychain won't give back, and alerting once when one expires: this host has no MCP OAuth |
| `Alt+Space` global shortcut, System Tray, launch at login, verified SHA-512 in-app updates, local `cantrip` CLI | |

For troubleshooting, see [updating and troubleshooting](updating-and-troubleshooting.md).
