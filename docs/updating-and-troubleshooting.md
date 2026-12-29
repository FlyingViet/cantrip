[User Guide](README.md) / Updates and troubleshooting

# Update Cantrip or fix a problem

Start with the symptom below. Avoid reinstalling, deleting caches, or resetting
permissions before checking the specific error.

## Update on Mac

### A downloaded Cantrip

A Cantrip installed from a release's disk image has no source checkout, so it
updates from GitHub releases instead. It checks for a newer release about once
an hour.

1. When one is out, the toolbar shows **New update**, and Settings › **About &
   Updates** › **Update & rebuild Cantrip** shows the latest release.
2. Click **New update** (or **Update and Restart** in the version section on
   macOS before 26). Cantrip downloads the release's disk image, checks its
   checksum and that Apple notarized it for Cantrip's developer, and stages the
   app beside the installed one. If no tab is busy it restarts into the new
   version; otherwise **Restart to Install** waits until you're ready.
3. From Cantrip Agent, Gateway or Gateway for Windows, **Download Update**
   stages the release without touching running tabs, and **Restart Cantrip**
   installs it.

Staging needs to write next to the app (usually in `/Applications`). If it
can't, download the new disk image from the
[releases page](https://github.com/FlyingViet/cantrip/releases/latest) and
drag Cantrip to Applications again.

### A source checkout

**Finish or stop important work first.** Updating rebuilds and relaunches
Cantrip, interrupting its running process and Remote connections.

1. Look for **New update** or **Rebuild needed** in the toolbar.
2. Click it and watch the pull/build output in the transcript.
3. Wait for the build to finish and the app to relaunch.
4. Press **Option+Space** to reopen it. Reconnect Remote clients if needed.

**New update** means the remote repository is ahead. **Rebuild needed**
means your checkout is newer/different than the running app.
Pulling source or running `make build` alone does not replace and relaunch the
app bundle.

To see which build you are on, open Settings › **About & Updates** › **Update &
rebuild Cantrip**, which shows the running and installed builds and runs
check, update, rebuild and restart. On macOS before 26, open the **gear** and
scroll to **Version**, which
lists **This build** (running), **Next launch** (a staged build waiting
for a reopen), and **Latest on GitHub**, each as version (build number),
commit, and date. The status line says whether you are up to date. Use the
refresh button to check GitHub now, **Update and Restart** to pull, rebuild,
and relaunch, or **Restart to Install** to activate a staged build. Restart
stays disabled while any tab is running, queued, or running a shell command.

A source build is made only from sources the [verification gate](../Verification/README.md)
has passed. **Update and Restart** runs the gate after pulling (a few minutes when
the sources changed; it needs Xcode and Java) and leaves the running Cantrip
untouched if it fails. Update and Rebuild from a paired device do the same.
`make app` on its own stops with the list of files changed
since the last pass; run `Scripts/verify-gate` first. `cantrip restart` refuses a
staged build whose stamp is missing or was made for another binary. The overrides
(`CANTRIP_VERIFY_OVERRIDE="why"` for the build, `cantrip restart --unverified "why"`)
are logged in `~/.cache/Cantrip/verify-gate/overrides.log`.

For a manual update, use Terminal, not a Cantrip task that you need to keep
alive. The following assumes the standard installation path:

```sh
cd ~/Coding/Cantrip
git status --short
```

If this shows changes, preserve/reconcile your work before updating; do not
discard it just to make the command succeed. With a clean checkout:

```sh
git pull --ff-only
make run
```

`make run` builds the app bundle, quits the old app, and opens the new one.
If a pull or build fails, stop at that error instead of assuming you are
running the new version.

While Cantrip is running, `make app` does not touch `Cantrip.app`. It stages
the signed build beside it as `.Cantrip.app.pending`, because macOS checks
Screen Recording, Accessibility, and other grants against the running app's
files. The next launch verifies the signature, waits for the previous instance
to exit, installs the staged build, and opens it. This happens for a manual
quit and reopen, `make run`, the in-app updater, and **Restart Cantrip** in
Cantrip Agent. When Cantrip is not running, `make app` replaces the app
directly. `CANTRIP_INSTALL_NOW=1 make app` forces the old immediate
replacement, which makes a running Cantrip report permissions as unavailable
until it reopens.

Each `make app` (and so every update) then clears old build folders to free
space: build output from an older SwiftPM build system and old test binaries in
`.build`, Xcode DerivedData for Cantrip Agent, the Home window and Cantrip
whose project checkout no longer exists (or package-only caches unused for a
day), and `/tmp/hermes-*` and `/tmp/cantrip-*` build folders older than a day. Current build caches and
anything a running process names are kept, and pruning never fails the build.
Preview it with `make prune-builds ARGS=--dry-run`; set `CANTRIP_KEEP_BUILDS=1`
to skip it.

The in-app updater attempts to stash tracked local changes and restore them.
If it reports a restore conflict, inspect `git status` and `git stash list`
and reconcile the changes before proceeding. Do not delete the stash blindly.

## Update on Windows

Open **Settings > Updates**, choose **Check for updates**, then **Download**
when a release is offered, and **Restart to update** when ready.
The installed app needs the updater included in version 0.2.0 or later.
Older installations can use the current installer from
[GitHub Releases](https://github.com/FlyingViet/cantrip/releases).

## The panel does not appear

**Mac:** check for the Cantrip sparkle in the menu bar. Use its
**Toggle (Option+Space)** item. If the app is not running:

```sh
open ~/Coding/Cantrip/Cantrip.app
```

If the menu works but the shortcut does not, check for another app using
Option+Space. If neither works, read the log using the command below.

**Windows:** if Alt+Space is taken by PowerToys Run or another launcher,
Cantrip reports the conflict and uses **Ctrl+Space**. Release the conflicting
shortcut, then click **Retry Alt+Space** in Cantrip or its tray menu.

## The backend is missing or not authenticated

1. Open Terminal or your backend's supported shell.
2. Run your selected CLI directly: `claude`, `copilot`, or `codex`.
3. If the command is missing, install that backend using
   [the backend guide](backends.md).
4. Complete the CLI's sign-in and confirm it can answer.
5. Return to Cantrip and choose that same backend.

On Mac, if it works in Terminal but is not detected in Cantrip, use
`command -v` to find its executable and fill in the backend path in Settings.
Do not paste a login token into the path or model field.

Cantrip keeps the CLIs up to date by itself and shows each one's last update in
Settings › Backends, with **Update now** for a CLI that says it's too old (see
[Keeping the CLIs up to date](remote-control.md#keeping-the-clis-up-to-date)).

## Copilot could not start: Bad file descriptor

On Mac, an older long-running Cantrip host can retain disconnected Remote
sockets until new backend processes fail with **Bad file descriptor**. This
can affect other backends too, even when their CLIs work in Terminal.

Update Cantrip, then restart it after important work finishes and retry the
failed message. The updated host releases disconnected sockets; restarting
also clears those retained by the old process. Signing out, deleting
conversation history, or resetting macOS permissions is not needed.

## macOS 26 and 27 support

Cantrip's deployment target is **macOS 14.0 or later**, not macOS 14 only.
The same Universal app supports macOS 26 without requiring an OS upgrade.
Building with Xcode 27 does not make macOS 27 the minimum, and an older minimum
does not prevent the app from running on newer macOS versions.

The release build succeeds with Xcode 27 on macOS 26. macOS 27 readiness is
currently build-level, not a claim of completed runtime testing on macOS 27.
Before treating a new OS release as fully supported, exercise the launcher,
typing/paste, voice, screen capture, permissions, login startup, Remote
connections, and each configured backend on a Mac running that OS.

Packaging checks both native architecture slices and their actual Mach-O
deployment targets, including bundled helpers/libraries, against the app's
`LSMinimumSystemVersion`. It also rejects app metadata that drops macOS 14
support. Newer SDKs and OS-specific features must retain availability guards
and fallbacks; the optional Apple Intelligence message summaries already check
macOS 26 and model availability. Intel support applies only to macOS versions
that Apple supports on that hardware.

Use the active Xcode's SDK for builds; a newer SDK does not need to be installed
on Macs that only run the packaged app. To package without interrupting sessions,
run `make app`, then quit and reopen Cantrip once active work is finished;
the reopen installs the staged build.
The checks below cover the app bundle, not external backend dependencies.

## Intel app or Rosetta compatibility warning

[Apple is ending general Rosetta support after macOS 27](https://support.apple.com/en-us/102527).
Cantrip's `make app` (also used by the installer and updater) builds Universal
`arm64` + `x86_64` code, so the app runs natively on Apple silicon and still
supports Intel Macs on macOS 14 or later. Its Swift package uses Apple's system
frameworks, with no third-party package dependencies.

Before signing or staging/replacing the existing app, packaging checks every bundled
Mach-O executable/library for both architectures and compatible macOS minimums.
An incompatible component stops the update and leaves the previous app in
place. To repeat that check:

```sh
cd ~/Coding/Cantrip
bash Scripts/verify-macos-architectures.sh Cantrip.app
```

This checks the app bundle, **not separately installed tools**. Claude, Copilot,
Codex, Node/Python runtimes, MCP servers, plugins' external commands, and local
model servers may have their own native dependencies. Update the particular
component named in macOS's warning to its **Apple silicon** or **Universal**
release; rebuilding Cantrip does not update those installations.

For a CLI, inspect the path configured in Cantrip Settings, or use
`command -v <tool>` in Terminal when no path is configured. `file -L /path/to/tool`
identifies a native binary's architecture; scripts require checking their
interpreter and any native addons too. A script or a directory named `arm64`
alone is not proof that all its dependencies are native.
On Apple silicon, use native installations (Homebrew normally lives at
`/opt/homebrew`, not Intel Homebrew's `/usr/local`) and reinstall native addons
with that runtime. Do not delete working backends or change permissions just
to suppress the warning. Restart Cantrip only after finishing active sessions.

## A model, effort, or context tier is rejected

Return to **Default** where offered and retry a short text question. Use only
model IDs and options supported by your installed CLI and account.
For Copilot, the model refresh control can rediscover available choices.
Provider quota and entitlement errors cannot be fixed by selecting a larger
context window.

## The agent answers but will not run tools

Check [action permissions](privacy-and-memory.md#let-an-agent-make-changes).
Safe mode can deny commands or edits rather than prompting for approval
inside this non-interactive workflow. Enable only the permissions needed for
the task; do not treat every tool failure as a reason to allow everything.

## The local model cannot connect

1. Confirm the model server is running.
2. Check **Base URL** includes the correct host, port, and `/v1`.
3. Check **Model** exactly matches an ID exposed by that server.
4. Supply its API key only if required.
5. Try the server's own client or `/v1/models` endpoint.

`localhost` and `127.0.0.1` mean the machine running Cantrip. If your server
is on another computer, use that computer's reachable, appropriately secured
endpoint. If text works but tools do not, confirm compatible tool calling.

## An image, selection, or screen capture is missing

For local Mac attachments, look for the staged chip before sending and choose
Claude, Copilot, or Codex rather than Local Model. For automatic screen
context, check both the toolbar toggle and macOS Screen Recording permission,
then relaunch if required. Hide/reopen Cantrip to get a fresh screenshot.

For Cantrip Agent, both apps must support uploads. Follow
[the exact picker and host requirements](remote-control.md#send-a-photo-or-screenshot-from-cantrip-agent).
Updating the source without relaunching the built host will not add image
support to a running old app.

## A request seems stuck

1. Open **Progress** and **Terminal** to see whether a tool is still working.
2. Click **Stop** if you want to cancel. The menu bar also has
   **Stop Current Request**.
3. Inspect completed work before resubmitting a command that changes things.
4. After a crash, use the offered resume control rather than blindly starting
   the whole task again.

**Escape** and **Hide Panel & Overlays** only dismiss UI. Cantrip also has a
15-minute inactivity watchdog; a quiet backend may eventually be canceled.

## Copilot restarts its runtime

Each Copilot tab keeps a Copilot CLI runtime between messages. That runtime can
crash after sitting idle for many hours (seen after 9.5 hours or more), which
used to show **Copilot session startup timed out** or leave a reply stuck until
the 15-minute watchdog. Cantrip now handles this itself:

- A runtime idle for two hours or more is restarted before its next message,
  resuming the same Copilot session, so the conversation is kept.
- If the runtime dies or stops answering before Copilot replies, Cantrip shows
  **Restarting Copilot** and resends the message once in a new runtime.
- If it dies after the reply started, the turn ends right away with a note
  instead of waiting for the watchdog, and resuming (automatic once, then
  **Resume** or your next message) continues the same session. Cantrip never
  resends a turn that already showed output or ran tools.

If Copilot still can't start after the automatic restart, check that `copilot`
runs and is signed in on the Mac. `~/Library/Logs/Cantrip.log` records each
start (`copilot: prompt accepted in …`) and runtime loss (`copilot: runtime lost …`).

## Keychain asks again and again while Copilot runs

Read the dialog's first line before answering:

- **"… wants to use the "login" keychain"** asks for your password because
  the login keychain is locked. Every scheduled job and Copilot tab that
  touches it asks again until it's unlocked. In Keychain Access, choose
  **Edit > Change Settings for Keychain "login"** and turn off **Lock after …
  minutes of inactivity** and **Lock when sleeping** if your organization
  allows it. Check from Terminal with
  `security show-keychain-info ~/Library/Keychains/login.keychain-db`.
- **"copilot wants to use your confidential information stored in
  "copilot-cli"/"copilot-mcp-oauth" …"** is an access prompt. Click
  **Always Allow**. Cantrip runs every Copilot process (tabs, the model
  list, usage and slash commands) from the Copilot CLI's signed binary, which
  keeps its path when Copilot updates itself.

Copilot CLI saves a refreshed MCP OAuth token (for example a `/mcp auth`
server) as a new `copilot-mcp-oauth` item for each session and doesn't remove
old ones, so these items pile up over time. They don't cause dialogs. To clear
old ones, delete `copilot-mcp-oauth` items you haven't used in days; keep the
`copilot-cli` items, which hold your GitHub sign-in.

## Remote will not connect

Work through these in order:

1. On the host, confirm Cantrip is running, the user is signed in, the Mac
   is awake, and **Remote control daemon** is enabled without an error.
2. Recopy the current **pairing token**. Regenerating it invalidates all
   previous pairings.
3. For LAN: put both devices on the same reachable network, allow Local
   Network access, and check host firewall rules. Guest/client isolation and
   blocked Bonjour discovery can prevent connection even on similar Wi-Fi
   names.
4. For fallback: confirm Tailscale is connected on both devices, run
   `tailscale serve status` on the host, and compare its HTTPS origin and
   loopback port with the saved settings.
5. Confirm the session is not private. Select an open session or create one.
6. Update and relaunch the host if the client reports incompatible data or
   missing image support.

Do not fix a connection problem by switching to public HTTP, exposing the
loopback port to the internet, or enabling Tailscale Funnel.

## Permissions are requested again after a rebuild

Changing the app's signing identity can invalidate macOS grants. From your
Cantrip checkout, inspect the signature:

```sh
codesign -dvv Cantrip.app 2>&1 | grep -E 'Signature=|Authority=|TeamIdentifier='
```

If it reports an ad-hoc signature rather than a stable certificate, run
`make cert`, resolve any certificate/trust error, then rebuild with `make run`
after finishing active work. Review Cantrip's permissions again in System
Settings. Avoid resetting all permissions as a first troubleshooting step.

If System Settings shows a permission enabled but Mac Access reports
**Reopen Cantrip on the Mac** (or older clients show **Not granted**), the
running app's files were replaced after it launched. Quit and reopen Cantrip;
do not re-grant or reset permissions.

## Free up disk space

Agents leave work behind: every Copilot CLI session keeps a folder in
`~/.copilot/session-state/` (with whatever the agent saved in its `files/`),
and agents often check out extra git worktrees. Cantrip cleans these up about
once a day, 10 minutes after it starts and then every 24 hours, without using
a model, and early whenever free space falls under 20 GB (checked every 5
minutes, at most once an hour while space stays low). If that cleanup leaves
less than 15 GB, one alert (on the Mac and paired devices) names the largest
things left; the next one comes only after space has recovered. Turn it off or
change how long unused sessions stay in **Settings > Clean up unused agent
sessions and worktrees daily**.

- **Sessions** are removed after 14 days without changes (3 to 365, the
  `storageSessionRetentionDays` setting). A session stays while an open or
  closed tab, a Home run or a tab transcript uses it, while a memory note names
  it (by its first 8 characters), while a running process holds it, and while
  it contains a git checkout with uncommitted changes, a stash or commits no
  remote has. This covers every Copilot CLI session on the Mac, including other
  tools' (such as a gateway that calls `copilot -p`) and Terminal sessions you
  could otherwise resume.
- **Screenshots in sessions that stay**: every image an agent views is also
  saved inside its session's transcript (`events.jsonl`). Once a session that
  stays (a tab's, one a note names, one holding unsaved git work) has had no
  changes for the same number of days and nothing uses it, each stored image
  becomes a 1×1 placeholder. The transcript keeps every event and its ids, so
  the session can still be resumed (without seeing those images), and the
  files keep their dates, so the session's age doesn't change. Your chat
  history in Cantrip is not affected. `~/.cache/Cantrip/storage-transcripts.json`
  remembers transcripts with nothing left to trim, so they aren't read again.
- **Worktrees** are removed only when they are inside a session folder,
  `~/.cache/Cantrip/` (child tabs' `worktrees/` included, and worktrees of a
  submodule's own repository) or a temporary folder, unlocked, unused, not an
  open tab's working folder or an unfinished child tab's, clean, and either
  every commit is on a remote and nothing changed for a day, or nothing changed
  or was committed for 3 days and their commits are on a branch (which is
  kept) or, for a detached worktree, on another branch, tag or remote. Each
  initialized submodule must be clean with nothing a remote doesn't have, too.
  `git worktree remove` (never `--force`) does it; git refuses a worktree
  holding submodules, so after those checks its folder is deleted and
  `git worktree prune` drops the record. Checkouts in your own folders, such
  as `~/Coding`, are never removed (only their git-ignored build caches,
  below). Records of agent worktrees that were already deleted are pruned.
- **Build output in worktrees that stay** (uncommitted or unpushed work, a
  recent commit): once nothing in the worktree changed for 12 hours, its
  git-ignored DerivedData, `.build`, `build`, `.spm`, `node_modules`, `dist`,
  `dist-electron` and `release` folders go, submodules included. Source, git
  state and anything git tracks stay. Open tabs' and child tabs' worktrees,
  locked ones and ones in use are left alone: `git worktree lock` keeps the
  cleanup away from a worktree entirely.
- **Simulators** from the [shared pool](#shared-simulators): a pool simulator
  or temporary copy booted for 15 minutes without a lease
  (`simulatorPoolIdleMinutes`, 5–1440) is shut down (the pool checks every 5
  minutes, whether or not this cleanup is on), one holding more than 10 GB of
  data is erased (never an iPhone Duo's, whose installed apps stay), a member
  the pool no longer keeps (an iPhone other than the pool's one, a second iPad,
  watch or TV) is deleted once no lease or process uses it, and a temporary
  copy without a lease for 24 hours is deleted. With **Also remove simulators unused for 3 days** (the
  `storageSimulatorCleanup` setting, off by default), other simulators go too:
  named ones nobody used for 3 days are deleted, Xcode's default ones are
  erased instead (they stay in Xcode's list) and ones whose iOS runtime is gone
  are deleted. A booted simulator the pool didn't make, one with a lease and
  one a running build or test names (xcodebuild, Maestro, simctl) are never
  touched, and runtimes are never removed.
- **Leftover temporary folders**: `tmp.*` (from `mktemp -d`) and `cantrip-verify-home-*` (test runs) in
  your account's temporary folder, once nothing inside changed for 24 hours and no
  running process has anything in them open. macOS clears that folder only when
  the Mac restarts. Nothing else in it is touched.
- **Build caches**, which the next build makes again: Xcode DerivedData
  folders that agents left in `~/.cache/Cantrip/` and nothing used for 6 hours,
  and SwiftPM checkout folders (`.spm`, `SourcePackages`) there unused for 3
  days; the same in checkouts in
  `~/Coding` and `~/Projects` after 7 days, only where git ignores them and
  nothing inside is tracked; and DerivedData in Xcode's folder or the
  [build disk](#build-disk) whose project no longer exists (a removed
  worktree's), after a day. A folder a running process uses stays, and so does
  one whose project is on a disk that isn't mounted. A SwiftPM folder also stays
  while a gate snapshot or another checkout of the repository points into it, or
  has a copy of it that was used in those 7 days. Every removal checks
  running processes again right before it happens.
- **Package caches** are measured each run and trimmed only while no build or
  install uses them: SwiftPM's (`~/Library/Caches/org.swift.swiftpm`, over
  6 GiB: entries unused for 14 days, oldest first), npm's (over 5 GiB:
  `npm cache verify`), `npx` packages unused for 14 days, pnpm's store (over
  3 GiB: `pnpm store prune`), CocoaPods' (over 4 GiB: entries unused for 30
  days) and Gradle versions no build used for 30 days (their caches and
  wrapper). `cantrip cleanup` prints each cache's size and cap.

Each run's report (`~/.cache/Cantrip/storage-upkeep.json`, the
`bytesByCategory` field) and `cantrip cleanup` say how much each kind of
removal freed. To see what would go, or to clean up now (`--simulators`
includes the other simulators for this run):

```sh
cantrip cleanup --dry-run --list --simulators
cantrip cleanup
```

Each removal is listed in `~/.cache/Cantrip/storage-upkeep.log`, and the last
result in Settings and `~/.cache/Cantrip/storage-upkeep.json`. Copilot's own
search index (`~/.copilot/session-store.db`) is left alone.

### Build disk

Large build output can live on another disk, such as a NAS: set the
`buildRoot` setting (`cantrip config set buildRoot /Volumes/Builds/projects`)
and Cantrip gives every agent it starts `CANTRIP_BUILD_ROOT`. Build scripts
that know it, such as the Home window build (`make home-window`) and
`make` in `Clients/CantripGatewayMac`, put their DerivedData in a folder per checkout below it.
Whenever that folder can't be written (the disk isn't mounted), they build in
the checkout as before and say so; a build never fails because the disk is
offline.

### New worktrees reuse installed packages

A child tab's worktree starts with copy-on-write clones (`clonefile`) of the
`node_modules`, `Pods` and SwiftPM `.spm` folders of the parent's checkout, or
of another checkout of the same repository, so it neither downloads nor stores
them again. A `node_modules` or `Pods` folder is cloned only when the
worktree's lockfile (`package-lock.json`, `npm-shrinkwrap.json`,
`pnpm-lock.yaml`, `Podfile.lock`) and `patches/` are identical and the source
was installed from that lockfile (npm's `node_modules/.package-lock.json`,
pnpm's `.pnpm/lock.yaml`, CocoaPods' `Manifest.lock`); SwiftPM checks out its
own pins, and a cloned `.spm` is set to use its own binary packages, not the
source's. Only folders git ignores in the worktree are cloned, and existing
ones are never replaced. Worktrees made by hand get the same with
`cantrip seed-worktree PATH`.

## Shared simulators

Tabs that test iOS apps share a small pool of simulators instead of making
their own. iPhone apps have one layout, so every iPhone request shares one
iPhone (iPhone 17 Pro on the newest iOS that runs it; the `simulatorPoolPhone`
and `simulatorPoolPhoneOS` settings). The iPhone Duo folds, so it keeps one
simulator per iOS version (iOS 27.1 unless `--os` names another; the
`simulatorPoolDuoOS` setting). There is one iPad, one Apple Watch and one
Apple TV.

```sh
UDID=$(cantrip sim acquire --device iPhone)
xcodebuild test -scheme App -destination "id=$UDID"
cantrip sim release
```

`acquire` prints the UDID of the pool's simulator for that kind, leased to the
tab (`CANTRIP_TAB_ID`). Any other iPhone model or iOS version (`--device
'iPhone 18 Pro' --os 26.5`) gets the pool's iPhone, and `acquire` says so on
standard error; for a bug only one model or version shows, add `--exact` to get
that one as a temporary copy that's deleted on release (never a new pool
simulator). The first time, it adopts the most recently used existing
simulator of that kind (a project's own one takes the name
`Cantrip Pool · …`) or makes one. While another tab holds it, you get a
temporary copy (`Cantrip Temp · …`), cloned from the pool's when it's shut
down so it keeps its apps. A lease ends when the tab's turn ends or with
`cantrip sim release`: the simulator is shut down and a temporary copy is
deleted. Outside a tab, a lease lasts 4 hours (`--hours N`). `cantrip sim list`
shows the pool and its leases, and `cantrip sim adopt UDID` makes an existing
simulator the pool's for its kind. Agents in Copilot and Claude Code tabs are
told to lease simulators this way, and a child tab's runs on its own leased
simulator don't wait for other tabs' tests.

Simulators take a lot of memory, so only a couple run at once:

- **One per tab.** Leasing another kind ends the tab's other leases first
  (`acquire` says so), unless a running process (xcodebuild, Maestro, simctl)
  still names that simulator.
- **At most 2 at once** (`simulatorPoolMaxBooted`, 1–8): pool simulators and
  temporary copies that are booted or leased count. Beyond that, `acquire`
  waits in line, first come first served, says why on standard error, and
  gives up after 10 minutes (`simulatorPoolWaitMinutes`, 0–120; `--wait
  SECONDS` for one request, 0 to fail at once) instead of making another copy.
- **Enough memory.** Nothing new is leased while macOS reports memory pressure
  or free plus compressible memory (`memory_pressure`'s "free percentage") is
  under 4 GB (`simulatorPoolMinFreeMemoryGB`; 0 turns the memory check off). A tab swapping
  kinds boots nothing new, so it goes ahead.

Child tabs that need a Simulator wait to auto-fork while that many are leased.

The pool shrinks on its own: a member it no longer keeps (an iPhone other
than the pool's one, say after `simulatorPoolPhone` changes, or a second iPad,
watch or TV) is listed under **Leaving the pool** in `cantrip sim list` and
deleted by the pool's upkeep once no lease or running process uses it; a booted
one goes after the idle time. `cantrip sim list` also shows how many are
booted and who waits in line. `cantrip sim tidy` runs the upkeep now and
prints the space it freed (`--dry-run` to preview). A process that names a
simulator's UDID (`xcodebuild`, Maestro, `simctl`) or an installed app open in it
counts as using it; the simulator's own launchd doesn't.

## Heavy builds take turns

Several tabs, child tabs, Home's background runs and GitHub Actions runners can
all build on one Mac at once, and a 16 GB Mac swaps when they do. With
**Settings › Home & tabs › Heavy builds take turns** on (off by default;
`cantrip config set buildQueueEnabled true`), they wait for one of a few build
slots instead:

- **What waits:** `xcodebuild` builds, archives and test runs (not `-list`,
  `-showBuildSettings` or other queries), `swift build`, `swift test` and
  `swiftc` compiles. Cantrip puts small shims for these three commands first on
  the PATH it gives agents and their terminals, so a script or `make` target
  that runs them waits too. A tool called by its full path (`/usr/bin/xcodebuild`,
  `./gradlew`) doesn't. Tools a build starts run in its slot.
- **How many:** **Builds at once** (`buildQueueSlots`, 2 by default, at most 4),
  and one at a time while macOS reports memory pressure or the Mac's load is
  more than 1.5 per core.
- **Who goes first:** your tabs (including Cantrip Home's chat), then child tabs
  and CI jobs in the order they asked, then Home's background runs.
- **Where it shows:** a waiting build's card says **Waiting for a build slot**
  with what's running and its place in line (on Copilot and Codex, which stream
  command output), and its time and estimate start once it gets a slot. The
  command prints `cantrip build queue:` lines while it waits. In Cantrip Agent, the
  **Background jobs** row in the tab drawer and the Duo sidebar counts the Mac's
  running jobs and adds a line such as "2 jobs running · 1 waiting". Home's
  **Background** list (iPhone, the Mac's Home window, Gateway for Windows, Cantrip for
  Windows' Home window and the browser Remote) has a **Jobs** section: each build, where it came from (a tab, a
  child tab, a CI job's repo and workflow, or a Home background run), its place
  in line and how long it has run or waited, followed by the Mac's other long jobs
  (below). Tap a job from a tab to open it.
- **Other long jobs:** the **Jobs** section also lists long work that doesn't go
  through the queue, whether or not the queue is on: shader compiles, exports,
  packaging, big copies, backups, a script left running. Any process group of
  yours counts once it runs under `caffeinate`, runs a build, compile or copy tool
  (`make`, `xcodebuild`, `swift-frontend`, `clang`, `metal`, `ffmpeg`, `rsync`,
  `restic` and similar), or keeps about a core busy for two looks in a row; it
  stays listed until it exits. Agents, apps and system processes never count,
  and a launchd service only while it runs one of those tools. Each shows the
  tab that started it (from the `CANTRIP_TAB_ID` Cantrip gives every command,
  else "Started outside Cantrip"), the project folder, **Waiting on disk**,
  **Idle** or **Paused** when it isn't simply running, what it's doing now and the
  last line of the log it writes. A build holding or waiting for a slot gets the
  same details from its own process group. Cantrip only reads `ps`, `lsof`, the
  logs jobs write and that one environment variable.
- **Steps:** a job with steps shows them as a row of segments, green for the
  steps done, the one it's on filled to its percentage (or sweeping), grey for
  those to come, with their names under it ("✓ pack ✓ check ● shaders 99% ○ Step
  6"). Steps come from lines its log prints, `[3/6] Name` (after a timestamp or
  tag such as `[12:01:32]` is fine) or `Step 3 of 6: Name`, the newest run when a
  `[1/n]` follows later steps; anything after the name such as `· compiling:
  42%` gives the step's progress. More than 20 steps is a compile counter
  (SwiftPM, Ninja), not steps. A job without them that's a shell running commands
  one after another (`prepare.py && publish.py`, or `a; if …; then b; fi`) shows
  those commands as its steps, leaving out tidying such as `cd`, `echo`, `mv` and
  tests. To give a long script of your own a pipeline, print a `[n/m] Name` line
  as it starts each step.
- **CI:** a self-hosted runner on the Mac uses the queue when its `.path` file
  starts with `~/.cache/Cantrip/build-queue/bin` (restart the runner after
  editing it). Its jobs count as CI jobs.

`cantrip build-queue` lists the builds running and waiting, then other long jobs.
Remote clients get the same list as `builds` in `GET /api/v1/home/background`
(`enabled`, `slots`, `limit`, `reason`, and `running`/`waiting` entries with
`title`, `source`, `since`, `tabID`, `tabTitle` and `job`; other long jobs have
`kind` "job", `source` "other" when no tab started them, and paused ones are
listed with the waiting; any entry may add `state` (`running`, `waitingOnDisk`,
`idle`, `paused`), `project`, `step`, `logFile`, `logLine`, `logUpdatedAt`,
`cpu` (percent of the Mac), `memory` (bytes), `processes` and `pipeline`
(`steps`, names in order with "" for one not named yet; `current`, from 1; and
`fraction`, 0–1, when the step prints a percentage)), and Home's session
summary carries `buildsRunning` and `buildsWaiting`, which count other long jobs
too; both are left out while the queue is off and nothing runs. Slots are file
locks in `~/.cache/Cantrip/build-queue`, so a build that crashes or is killed
never keeps one, and the queue works while Cantrip itself is closed. Turning
the setting off removes the shims.

## Find diagnostics for a bug report

On Mac:

```sh
tail -n 80 ~/Library/Logs/Cantrip.log
cantrip runs
```

The log rotates at 10 MB; older lines are in `Cantrip.log.1` to `.3`.

`main-work: step=<name> ms=<duration>` names a step of the engine's own work
that kept its main thread busy for a quarter of a second or longer. The steps
after a Home background run and the snapshot for remote clients are timed.

The background engine and a headless host record what keeps their main thread
busy. `main-block: kind=process caller=<file>:<line> exe=<name> ms=<duration>`
is a command that was run on the main thread. `main-stall: start sample=<path>`
and `main-stall: end ms=<duration>` mark a stretch of 2 seconds or more in which
the main thread took no work; the sample is one second of every thread's stack,
in `~/Library/Logs/Cantrip-main-stalls/` (at most 24 an hour, the newest 60 kept).
A stall without a sample says why: `start sample=skipped reason=…` when that
limit is reached, `start sample=later` and then either `main-stall: sample=<path>`
or `end … sample=missed reason=…` when two samples were still being written, and
`main-stall: sample=failed reason=… file=<name>` when the file couldn't be written.

When a log line can't be written (a full disk, a log folder Cantrip can't write
to), Cantrip keeps running and drops the line. It says so at most once a minute
on standard error and in the system log (category `log` under Cantrip's bundle
identifier), and the first line written afterwards says how many lines are
missing and why. After the background engine exits unexpectedly,
lines starting `recovery:` say whether it came back and what Cantrip did to
start it ([Background engine](headless.md#keep-agents-running-when-cantrip-quits)).

Include your OS version, backend, the exact error, the relevant build identity
from the startup log, and steps to reproduce. Redact pairing tokens, API keys,
private prompts, personal paths, and image content before sharing logs or
screenshots. Do not publish an entire memory vault or run journal.
