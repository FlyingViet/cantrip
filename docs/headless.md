[User Guide](README.md) / Headless host

# Run Cantrip without windows (headless)

**Platform: macOS only.** A Linux host isn't built yet. A headless host runs Cantrip's
sessions, Remote control, Cantrip Home and the `cantrip` CLI with no panel, menu
bar icon or hotkey. Use it on a cloud Mac, a Mac you reach over remote desktop or
SSH, or any Mac nobody sits at, then drive it from Cantrip Agent, Cantrip Gateway
Mac or the browser Remote.

The menu bar app and the headless host use the same sessions, settings and pairing
token, but only one can run at a time.

## Keep agents running when Cantrip quits

On a Mac you use at the screen, Settings › **About & Updates** › **Keep agents running when
Cantrip quits** runs the headless host for the app. Cantrip registers a login item (listed under
Cantrip in System Settings › General › Login Items & Extensions) that runs its own engine with no
windows, and Cantrip.app connects to it like Cantrip Gateway does: the menu bar opens the Home
window, and Settings opens the same pages. Quitting, updating or restarting the app leaves tabs,
Cantrip Home and paired devices running.

⌥Space opens the panel: the Home window's chat in a floating panel that opens where the pointer is
and goes away when you click elsewhere (pin it to keep it up). Its menu switches between Home and
your tabs, on the same Mac and tab as the Home window. As you type it suggests apps and files on
this Mac (Return opens the app, ⌘Return asks Cantrip instead). ⌥⇧Space attaches the text selected
in the front app, and with **Attach screen** on, screenshots taken as the panel opens go with your
messages; both show as chips you can remove. With Settings › Appearance › Interface set to Window,
⌥Space opens the Home window instead.

- Turning it on or off waits until no tab or Home task is working, then hands the tabs over.
- Updates (`make app`, the release updater) are staged beside the app as usual. The engine installs
  one and restarts once nothing is working; the app reopens into it when you aren't using it.
- There is one Cantrip.app window process at a time: opening another (for example `open -n`, or a
  copy of Cantrip.app from another folder) brings the open one forward and quits.
- The engine's notifications (finished runs, input needed, handoffs, sign-in and storage alerts)
  appear while Cantrip.app is open.
- `cantrip status` says "background agents for Cantrip.app"; `cantrip daemon restart` restarts the
  engine. To stop it, turn the setting off.
- If the engine exits unexpectedly, macOS starts it again. Cantrip checks that it did: when no
  engine is running 30 seconds after it went down, Cantrip registers the login item again (macOS
  may show its "background item added" notice), and if that doesn't bring it back within 20
  seconds, starts the engine itself. This covers a crash after Cantrip.app was rebuilt or updated
  in place, where macOS refuses to start the item it registered for the older build.
  `~/Library/Logs/Cantrip.log` records each step in lines starting `recovery:`. The engine is left
  stopped when you turned the setting off or the item needs your approval in System Settings.
- The engine lives in your login session. When that ends without a restart, it stops until someone
  logs in: [A lost login session](#a-lost-login-session).
- It needs macOS 26 and the Home window, and it can't be combined with `cantrip daemon start`.
- The panel in this mode doesn't have the extensions pane, side-by-side council panes or on-screen
  tooltips yet.

## A lost login session

macOS ends your login session when its window system (WindowServer) hangs for 40 seconds, for example
on a Mac that is out of memory. The Mac stays on at the login window, but nothing of yours runs, and
Cantrip comes back only at the next login. It can't start earlier: outside a session your Keychain is
locked, so a host there couldn't read its pairing key or your agents' sign-ins. Automatic login doesn't
help either, because macOS does it only when the Mac starts. `~/Library/Logs/Cantrip.log` then says
`recovery: the login session ended`.

On a Mac that logs in by itself (System Settings › Users & Groups › **Automatically log in as**, which
needs FileVault off), an optional system job can restart it for you. Installing it needs an administrator:

```sh
sudo Scripts/lost-login-restart.sh install     # in the cloned repo
Scripts/lost-login-restart.sh status           # whether it's installed, and its last lines
sudo Scripts/lost-login-restart.sh uninstall   # removes everything it added
```

It looks once a minute and restarts the Mac when your session has been gone for 10 minutes. Tabs then
resume as after any restart. It doesn't restart when automatic login is off or FileVault is on, when
someone else is logged in at the screen, when nobody has logged in since the Mac started, or when it
did so in the last 6 hours. A log-out by hand counts as lost too, so uninstall it on a Mac you log out
of. It changes no setting. What it adds: `/Library/LaunchDaemons/com.cantrip.lost-login-restart.plist`,
the script's copy in `/usr/local/libexec`, `/var/db/com.cantrip.lost-login-restart` and
`/var/log/com.cantrip.lost-login-restart.log`.

## Set up

1. Build Cantrip and put the CLI on your PATH: from the cloned repo run
   `./install.sh`, then `make app`.
2. Install and sign in to the agent CLI the host will use, for example
   `npm install -g @github/copilot`, then run `copilot` once and sign in.
3. Pick the backend: `cantrip config set backend copilot` (or `claude`,
   `codex`, `agy`, `local`).
4. Start the host: `cantrip daemon start`. It runs now and at every login, and
   launchd restarts it after a crash. In tmux, screen or a container, use
   `cantrip daemon run` instead. Agent CLIs and shells the host starts keep
   that terminal's PATH order; Cantrip adds `~/.local/bin`, `/opt/homebrew/bin`
   and `/usr/local/bin` only when they're missing, ahead of the system folders.
5. Check everything with `cantrip doctor`.

## Pair a device

Run `cantrip pair`. It prints a QR code, a `cantripagent://pair` link and the
values to type in by hand. Scan the code with the iPhone camera (or open the link
on the device) and Cantrip Agent opens its pairing form filled in; confirm to save.
The QR code and link contain the token, so show them only on your own screen and
don't paste or screenshot them anywhere else.

How the device reaches the host:

| Route | When | What to do |
|---|---|---|
| Local network | Same Wi-Fi or LAN | Nothing: the app finds the host by its token. |
| Tailscale | Anywhere on your tailnet | `tailscale serve --bg 8765` on the host; `cantrip pair` then includes its `https://…ts.net` address. |
| HTTPS forward | Codespaces-style port forwarding or your own proxy | Forward port 8765 over HTTPS and run `cantrip pair --url https://…`. |
| Direct address | Another network that can reach the host's IP | `cantrip pair --direct` (or `--direct HOST:PORT`). |

The HTTP API only listens on 127.0.0.1, so it's reachable through Tailscale Serve
or a forward, never directly. The direct and local-network routes use the
encrypted TLS-PSK listener.

`cantrip pair --rotate` replaces the token; devices paired before must pair again.

## Commands

| Command | Does |
|---|---|
| `cantrip daemon start` / `stop` / `restart` | Install and run the launchd service / stop it and remove it from login / restart it (installs a staged update) |
| `cantrip daemon run` | Run in the current terminal until Ctrl-C |
| `cantrip daemon logs [-f]` | Show the host log |
| `cantrip status [--json]` | Mode, build, tabs and Remote state |
| `cantrip fleet route ID [--json]` | Select an authenticated [worker link](#fleet-ssh-routing) before a command or transfer |
| `cantrip pair [--url URL] [--direct [HOST:PORT]] [--name NAME] [--rotate] [--no-qr] [--json]` | Pairing QR code, link and details |
| `cantrip config` / `get KEY` / `set KEY VALUE …` | Read and change settings |
| `cantrip doctor` | Check the host, Remote, the backend CLI and Tailscale |
| `cantrip cleanup [--dry-run] [--list] [--json]` | Remove unused agent sessions and worktrees now ([details](updating-and-troubleshooting.md#free-up-disk-space)) |
| `cantrip tab list` / `read ID` / `ask ID "question"` / `reply ASK_ID` | Look into other tabs ([details](sessions-and-council.md#look-into-other-tabs)) |
| `cantrip handoffs [--days N] [--json]` | Where Home's handoffs went, with open tabs and recent child tabs ([details](sessions-and-council.md#see-where-handoffs-went)) |
| `cantrip api [--json]` / `api key new` / `api key clear` | The OpenAI-compatible API: where it listens, its backends, calls per consumer, and its proxy key ([details](backends.md#serve-your-backends-to-other-apps-openai-compatible-api)) |

Settings use the same names as `~/.cantriprc`. Common ones: `backend`,
`copilotModel`, `copilotEffort`, `allowActions`, `remoteControlPort`,
`remoteLANPort` (0 = any free port), `cantripHomeEnabled`, `memoryEnabled`,
`memoryPath`, `storageUpkeepEnabled`, `storageSessionRetentionDays` (3–365,
default 14), `limitFallbackBackends` (`off` or comma-separated backend names, each optionally
`:model:effort` and listed again with another model, tried in order; `cantrip
config` shows them as `limitFallbackEntries`; see [usage limit fallbacks](backends.md#fall-back-when-a-backend-hits-its-usage-limit)),
`openAIEndpointEnabled`, `openAIEndpointPort` (default 11439), `openAIEndpointModel`
(`backend:model`, or empty for the tabs' model), `openAIEndpointEffort` and
`openAIEndpointContextTier` (see [OpenAI-compatible API](backends.md#serve-your-backends-to-other-apps-openai-compatible-api)).
The simulator pool's `simulatorPoolPhone` (default `iPhone 17 Pro`),
`simulatorPoolPhoneOS` (empty: the newest iOS that runs it),
`simulatorPoolDuoOS` (default `27.1`), `simulatorPoolMaxBooted` (1–8, default
2), `simulatorPoolMinFreeMemoryGB` (0–64, default 4),
`simulatorPoolWaitMinutes` (0–120, default 10) and `simulatorPoolIdleMinutes`
(5–1440, default 15) are described in
[Shared simulators](updating-and-troubleshooting.md#shared-simulators).
Run `cantrip config` for the full list.

## Fleet SSH routing

For a Mac worker reachable on multiple networks, add an optional `sshRoutes`
object **inside that worker** in `~/.cache/Cantrip/fleet/workers.json`. Keep
the directory `0700`, the file `0600`, and real names and addresses out of Git.
Replace both IP placeholders with the worker's private LAN and Tailscale IPv4
addresses. Use a trusted SSH config alias that already authenticates in batch
mode. For nonstandard ports configure an explicit `HostKeyAlias`.

```json
{
  "sshTarget": "render",
  "sshRoutes": {
    "alias": "render",
    "bonjour": "render.local",
    "ethernet": "<LAN IPv4>",
    "tailscale": "<Tailscale IPv4>",
    "bridge": "bridge0",
    "peerBridge": "bridge0",
    "ethernetInterface": "en0"
  }
}
```

The last three interface names are optional and shown at their defaults.
Only the matching `sshTarget` opts in. Removing `sshRoutes` or selecting a
different target preserves ordinary SSH behavior. This does not edit SSH
config, interrupt connections or redirect unrelated HTTPS/voice endpoints.

* `cantrip fleet route ID --refresh` shows the selected link, interface and
  address. `--via thunderbolt`, `--via ethernet` or `--via tailscale` pins
  one invocation without fallback or changing the automatic choice.
* `cantrip fleet ssh ID -- uname -m` passes separate arguments literally;
  one argument is a remote shell command. Stdin and stdout are passed through.
* `cantrip fleet scp ID -- :file ./copy` and `cantrip fleet rsync ID -- ./src/ :dest/`
  take one remote `:path`. Both directions use the same selector and SSH identity.
* Fleet status, pick, run and fanout share selection. `status --refresh`
  refreshes telemetry; `route --refresh` also bypasses the route cache.
  Job attempts and shard results expose `route` in JSON. Only failures known
  to precede dispatch can move work to another worker. After a timeout or SSH
  exit 255, inspect the original job before resubmitting.

Bonjour is scoped to the bridge (650 ms); candidate addresses must match the
kernel route and pass a bounded, strict SSH probe. An authenticated fallback
can supply the current peer bridge address if Bonjour misses it. No subnet
scanning or host-key enrollment. The per-alias private cache coalesces bursts
for two seconds; later uses revalidate authentication. Fallback routes retry
the preferred link on demand after 12 seconds, direct discovery refreshes
after 60 seconds, and all-down decisions expire after four seconds. Fleet
telemetry and worker backoff have separate lifetimes. Selection never moves
an existing session.

### Space providers

For a provider streaming a script on stdin, use the installed Mac binary with
an argument array rather than a shell string. Replace the previous SSH call,
not just its hostname. Never prepend a fixed `ControlPath`, unlink a socket
or retry a failed dispatch. For example, with `binary` set to the absolute
path of `Cantrip.app/Contents/MacOS/Cantrip`:

```python
result = subprocess.run(
    [binary, "fleet", "ssh", worker_id, "--", "python3", "-", *args],
    input=script, text=True, capture_output=True, check=True, timeout=20,
)
```

For a caller that needs raw OpenSSH, `fleet route ID --json` returns
`route`, `interface`, `address` and `ssh` (the full, validated argv prefix).
Append one remote command to `ssh` and launch it once without `shell=True`.
Do not cache this prefix across invocations. A failed selection exits 69
without sending the caller's command. Treat diagnostic addresses as local.

## Gates on other fleet machines

A ship gate whose `.cantrip/gate-scheduling.json` entry has a `fleet` policy
(`capability`, `toolchain`: `xcode`, `node` or `python`, and optional
`dependencies` folders such as `node_modules`) can run on another Mac of the
fleet when a child tab merges or with `cantrip gates run --fleet`. It is opt-in
per worker: add `"gateOffload": {"enabled": true}` to that worker in
`~/.cache/Cantrip/fleet/workers.json`. A worker is used only when all of this
holds, checked just before the gate starts; otherwise the gate runs on this Mac:

- no lease named `fleet-exclusive:<worker id>`, or named in its
  `gateOffload.exclusiveLeases`, is held. Take one around a benchmark or A/B
  run: `cantrip lease acquire fleet-exclusive:studio --ttl 7200`;
- no process matching `neverInterruptProcesses` or
  `gateOffload.protectedProcesses` runs there;
- one SSH round trip takes at most a second (`gateOffload.maxProbeSeconds`), its
  CPU is at most 75% busy, and 20 GB of disk and a fleet slot are free;
- its toolchain is equivalent: the same Xcode build (so the same SDKs; a
  matching install is selected with `DEVELOPER_DIR`), the same Node.js major
  version, or the same Python minor version. A pass on another SDK never counts.

The commit is pushed to the worker's own checkout
(`~/.cache/Cantrip/gate-remote`), the gate runs there at low priority, and a
watchdog stops it (only it) the moment a protected process starts. Only a clean
pass there counts, and it is recorded with the machine and toolchain; a
failure, timeout, dropped connection or interrupted run is decided by running
the gate on this Mac, so another machine never fails a gate. Simulator gates
never leave this Mac. Each decision is one `gates:` line in the host log:
`[windows-client-ship] passed on studio · node v26.13.0 (here v26.12.0) · 14.2s`.

## Good to know

- **Pairing token:** kept in the Keychain. When a headless host can't use the
  Keychain (an SSH-only Mac, where the login Keychain stays locked), it uses
  `~/Library/Application Support/Cantrip/remote-token` instead, readable only by
  you. Once that file exists, the app uses it too.
- **Local control:** the CLI talks to the host over `~/.cache/Cantrip/cantrip.sock`,
  which only your user can open.
- **Not available headless:** View Mac and screen context need someone logged in
  at the screen with Screen Recording allowed; voice and Mac notifications are
  off. macOS permission prompts can't be answered remotely, so grant them at the
  Mac first if a task needs them.
- **Updates:** `make app` stages a new build; Cantrip installs it once no tab, queue, shell
  command or Home job is running (checked twice, 30 seconds apart), or `cantrip daemon restart`
  installs it now. Installing restarts Cantrip, which stops each running turn's background agents
  and shells, so an update waits for them. Once one has waited 20 minutes, `cantrip status` and
  the log name the tabs holding it and why ("working", "waiting for your answer", "2 background
  tasks running"), and each running turn is told once per build to finish at its next natural
  stop: remaining waits go to `cantrip schedule wait` (which survives the restart) and the turn
  ends. Nothing is interrupted to install.
  A queue that won't start by itself doesn't hold an update: one you stopped, one held for Continue
  after a failed run, or one waiting for the network. Its messages and the hold come back after the
  restart. A queue waiting because run history can't be saved does hold it ("messages queued until
  run history can be saved again"), since its messages aren't saved yet; it continues, and the
  update installs, once the journal recovers.
- **Switching back to the app:** `cantrip daemon stop`, then open Cantrip. If the
  service is running, the app explains that and quits.
- **Troubleshooting:** `cantrip doctor`, `cantrip daemon logs`, and launchd's
  output in `~/Library/Logs/Cantrip-daemon.log`.
