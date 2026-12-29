# Cantrip Gateway for Windows

Cantrip Home on a Windows PC, built to match [Cantrip's Mac Home window](../README.md) in design
and features: Pip, Home chat, every project tab, Tasks, Artifacts, Background runs and voice,
all from [Cantrip](https://github.com/FlyingViet/cantrip) running on your Mac. It's a client,
so everything you send runs on the Mac, the same as the iPhone and Mac apps.

## What's in it

- **Personal mascot (optional).** A private pack configured on the paired Mac appears by
  default in Pip's existing surfaces. Customize Mascot can turn it off; choosing a built-in
  look also turns it off, and outfit thumbnails remain the originals. Only that preference
  is saved on this device: artwork is fetched over the paired transport, kept in memory,
  and discarded when the pack disappears, personal mode is disabled, or Macs change.
  Animation pauses offscreen/hidden and respects reduced motion. Pack errors appear in
  Customize Mascot without blocking chat.

- **The Mac app's window.** A floating sidebar with Pip (same moods and outfits), Chat,
  Tasks and Artifacts with their badges, and every project tab (status, a gear and count while
  it has background tasks running, age, drag to reorder, right-click actions), grouped under collapsible sections when the Mac has any
  (Move to Section, drop on a header, section menus; drag a header onto another, or focus it
  and press Alt+↑/↓, to reorder sections; **New Section** at the end makes an empty one; deleting
  a section with tabs asks first and keeps its tabs). Child tabs sit indented under their
  parent with a branch mark. A tab whose child merges, or whose own merge gates run, lists
  under Active with a checklist mark and **Checks running** (`checksRunning`/`checksDetail`;
  the local Windows host sends them for its child tabs' pre-merge gates too), apart from the
  hourglass of a tab waiting on a `cantrip schedule wait`. A unified toolbar with Background, delivery (Auto, Queue,
  Redirect, Inject) and More. No refresh button: like the Mac app, it polls the Mac every
  1.5 seconds while the tab you're viewing is working, has queued messages or the connection
  is down, every 5 seconds otherwise, and at once when the window comes to the front.
- **Chat.** Replies with Markdown and the Mac's image previews, reasoning steps, each turn's
  Activity in the inspector (it opens at the newest step and follows new ones while the turn
  streams; scroll up and **Jump to latest** brings you back; tool steps show their title, tool,
  time and duration with Input and Output folded behind the step header or **Details ›**, a
  failed step shows its first error line, and reasoning text and Progress notes stay open), MCP App
  views, a live agent browser card (click for a larger view; Escape closes it), subagent cards (running ones pinned above the composer), handoff cards with
  **Open tab** (a failed handoff whose tab is resumed reads **Working in tab** again, then its real outcome, with
  the earlier failure as a history line: *Failed 1:05 PM · resumed 1:20 PM*), child tab cards (the request, replies and files; merge state; the merge
  question on a conflict) and a child's banner with **Open parent**, thread tags in Home, drawn
  like inline replies in Messages (a reply from a different thread than the message above
  quotes its prompt, joined to it by a curved line that runs on past the replies right after it
  in that thread; a prompt whose replies got split up says
  "N Replies"; either opens the whole thread over the blurred window, even before older
  messages load), questions answered in the reply panel, approvals and sign-ins inline,
  prompt token usage, each prompt's Privacy Gate route (a small badge under it, with the Mac's reason as its tooltip;
  the gate is set up on the Mac), older history loading as you scroll up, and Start Fresh. **Delete Message…**
  in a prompt's, reply's or error's menu (its ⋯ button, or right-click) asks first, then removes that
  message and its reply from the tab's history on the Mac, so the model won't have them anymore;
  messages deleted from another device disappear too (needs a Cantrip version that offers it; not
  while the tab is working).
- **Waiting for you.** Questions, permission asks, action cards, child tabs that need a choice, Muse requests and
  handoffs waiting on you, from Home and every tab on the Mac, come first in the inspector's **Live** pane with their
  chat card and buttons; the inspector button counts them. A Windows host doesn't list them yet: its tabs show only a
  row that opens the tab. A new action card shows a
  Windows notification that opens it (while the app runs and its window isn't minimized), and a child tab's
  **Waiting for your approval** opens it too.
- **Slash commands.** Type `/` in a tab's or Home's composer to see the tab backend's
  commands, custom commands and skills, as the Mac lists them (needs a Cantrip version that
  offers them; older ones keep the composer as it was).
- **Mention a tab.** Type `@` at the start of a word in Home's or a tab's composer to pick
  one of the Mac's open tabs (filtered as you type; ↑/↓, Return or Tab picks, Esc closes).
  The pick shows as "@Tab name" with a chip, and the message carries that tab's ID so Cantrip
  reads, asks or hands work to exactly that tab. Mentions in the conversation show as
  "@Tab name" and open the tab when clicked. Private tabs are never offered (needs a Cantrip
  version that supports mentions; older ones show no list).
- **Attachments.** Up to 4 images, a video and up to 5 files per message (pasted into the
  message box, dropped or picked), uploaded resumably the way the Mac app sends them. Copied
  text still pastes as text, even when Excel or Word put a picture of it on the clipboard too.
- **Terminal.** The toolbar's terminal button (or Ctrl+`) opens the tab's shell on the Mac
  under its conversation: the same persistent shell as the Cantrip panel's terminal mode, so
  `cd`, exports and history carry across devices, and the agent's own commands show up too.
  Up/Down browse history, Ctrl+C interrupts (or copies when text is selected), and the pane has
  Clear, Restart Shell and Close; drag its top edge to resize. Line-based, so full-screen
  programs such as `vim` don't work. Not in Private Local (needs a Cantrip version that offers
  the terminal).
- **Tasks and Artifacts.** Scheduled tasks with runs, workspaces and their records;
  artifacts with thumbnails, the image viewer, Save As and Delete. **Save As…** opens a Save
  dialog in Downloads and writes the Mac's original file straight to disk; an artifact in a
  folder also offers **Save "<folder>" Folder as Zip…** for every artifact in that folder.
  Downloads use the paired routes only (direct TLS-PSK or HTTPS), never a link.
- **Cards.** Cards under a reply are drawn from the generic blocks the Mac sends (`cards`), so a
  new kind of card needs no Gateway update: weather (now, the next 12 hours and 10 days, or
  **Forecast unavailable** and why), places on an interactive map with their list (floating over
  the map, or under it in a narrow window; choosing a place focuses its pin), link previews with
  the page's image and the site's icon beside its domain, flights from a Kiwi.com search (cheapest and fastest marked, **Book**) and
  cards from tools, such as a package's status. Panel cards end with the update time and their
  source's attribution; buttons open only public web pages (a place's phone number is shown, not
  dialed), and every row has a screen reader label. Replies from older Macs keep their weather,
  map and link cards.
- **Cards on Home's tasks.** The same cards show under a finished run's result in the Background
  list and under each run's summary in a task's Edit Task sheet. A workspace shows the cards the Mac
  builds from its records above the list (for example bills due in the next 7 days; hidden while
  searching), then its latest run's time, summary and cards. A record in a workspace with weather or
  map cards opens with the event's forecast and venue map on top, refreshed every `refreshAfter`
  seconds while it stays open (the last cards stay through a failed refresh, retried a minute
  later) and never once it closes. Older Macs that send no cards show runs and records as before.
- **Views.** Screens Cantrip Home builds on request from live data ([Views](../../../docs/views.md)): **Views** sits
  above the tasks in Tasks as a grid of thumbnails (as many columns as fit, up to 6), pinned first, each with its
  icon, a pin and a lock (private views), its subtitle or when it was updated, and a small preview of its first
  numbers and chart drawn from its live card (refreshing or a problem shows under it; right-click to Pin, Unpin or
  Delete). The **Views** and **Tasks** headings collapse their sections (remembered on this PC); thumbnails load only
  while the grid shows, two at a time, again when the view changes or its `refreshAfter` runs out, and never ask the
  Mac to refresh. A view saved on the Mac appears at the next poll. A view opens in place with Back, **Refresh**, **Pin**/**Unpin**
  and **Delete** (asks first), its card at a readable width, fetched again every `refreshAfter` seconds while it's
  open. Views draw the new blocks: section headings, tables (real column headers, a label per row, scrolling
  sideways), tabs (a tab list; arrows, Home and End move between tabs), line and donut charts with a legend and
  each point labelled for screen readers, and the view's buttons, which ask first (the button's own question,
  **Cancel**) and then run on the Mac: a link opens in the browser (web pages only), a record opens in its workspace
  (Back returns to the view), a task's run says it started, Refresh redraws the view, and a question goes to Home's
  chat. Buttons only appear on a view's screen, never under a chat reply. Macs without views show none.
- **Upcoming.** Everything set to run later ([Upcoming](../../../docs/cantrip-home.md#upcoming)) sits between Views
  and the tasks in Tasks under its own collapsible heading with its count (**Upcoming · 12**, remembered on this PC):
  **Next up** (the first 6, then **Show all**), **Waiting**, **Repeating** and **Paused**, each row with its title,
  when it runs in this PC's time ("Today 10:35 PM", "Tomorrow 3:00 AM", a weekday within a week, else the date) or
  its schedule, who set it up, and its detail. Its small button is the Mac's **Cancel**, **Stop** or **Pause**, which
  asks first with the Mac's question (**Keep** backs out), or **Resume**, which acts at once; the Mac's answer
  replaces the list and its message shows briefly. The list is fetched with its revision with each Home poll while
  Tasks shows; Macs without it show no section.
- **Sheets.** Background runs (answer a waiting run in place; every tab's running background
  tasks under **In tabs**, with Stop; the Mac's long jobs (builds taking turns and other long work, each with a bar of its steps) under **Jobs**; **Full Log**
  opens Cantrip Home's background log, every run's report with its cards, read-only with no
  composer, and **Background** in the toolbar goes back), a tab's background tasks and
  queue (each message's suggested plan, **Run in child tab**, Send now, Remove), Model Settings (the tab's backend: the Mac's, or Copilot, Claude Code, Codex or Antigravity for that tab alone, showing that backend's models, each by the Mac's name for it when it has one, such as `opus — Opus 5.5` on Claude Code; with the Mac-wide usage limit fallbacks: add, reorder and remove backups, pick each one's model and effort, and list a backend again, the Mac's own included, with another model; and Private Local), Rename, Usage Limits (Claude Code, Antigravity, Codex and Copilot, with each model's own limits), Cantrip Memory (formatted
  Markdown or its source), GitHub Builds, Update & Rebuild Cantrip, Mac Permissions & View Mac, MCP Servers, and Skills & Rules
  (the Mac's one skills library: switch a skill on or off for every backend, see which backends
  see it and its problems, Relink, the folder rules, and a rules drift check with **Check now**;
  older Macs say to update Cantrip).
- **Background windows.** While agents on the Mac use apps in the background, a button in the
  toolbar shows them live, with Open Tab, Show on Mac and Stop
  ([docs](../../../docs/agent-windows.md)).
- **Voice.** Dictation from the composer's microphone and Voice Mode (hold the microphone),
  with speech recognition running on this PC after a one-time model download, and replies
  read aloud with a Windows voice.
- **Location (off by default).** **Settings › Location › Share location with messages** sends this
  PC's location from the Windows Location service with each message (rounded to about 1 km unless
  **Precise location** is on, plus its time zone; one reading is reused for up to 15 minutes), so
  "what's the weather today" or "coffee near me" is answered for where the PC is, and the reply
  names the place. It goes only to the paired Mac and isn't saved; while it's off, the Mac uses
  its own location and says so. If Windows blocks it, turn on **Settings › Privacy & security ›
  Location** for desktop apps.
- **Encrypted direct connection.** The app talks to the Mac's TLS-PSK listener (the same
  pairing token) on your home network or over Tailscale, with no certificates and no open
  port on the PC, and falls back to the Mac's Tailscale HTTPS address.
- **Several Macs.** Settings keeps a list of Macs, like the Mac app; pick one to connect.
- **The Mac's settings.** Settings draws the Mac's own settings from the list it serves
  (`/api/v1/settings`), as Cantrip Agent does: Remote control, ports and **Replace Pairing Token**
  at the top of Connection, the OpenAI-compatible API and CLI paths on Tools & sign-ins, and pages
  for Models, Home & tabs, Memory and About & Updates. Changes save as you make them (typed ones on
  Enter or leaving the box), sections such as each backend's model open as their own page with a
  back arrow at the top left (Alt+Left, Esc, Backspace outside a box and the mouse's back button
  also go back), and Settings reloads when another device changes something. A change that could cut this PC off (a port, the
  pairing token) shows **Keep** and **Undo** with a countdown; the Mac undoes it by itself if it
  isn't kept. Replacing the pairing token saves the new one for this Mac and keeps the change with
  it; the window never sees it. Paths, Remote control and View Mac show read-only (they change at
  the Mac). Older Macs show none of this.
- **Pause Agent.** A switch under the connection status in Settings (or Ctrl+Shift+P) stops
  every request from this PC until you turn it off; chat shows **Agent paused** with **Resume**.
- **Tools & sign-ins.** **Backends** lists Copilot CLI, Claude Code, Antigravity and Codex on the Mac:
  installed path and version (or "Not installed"), signed in or not with the account and sign-in
  method (never a token), each quota window's use and reset time, the last successful run, the last
  sign-in error from a real run and when it was last checked (the Mac checks without model calls,
  so no quota is spent). A signed-out backend's summary says routing skips it. **Check now** checks
  one again (**Check all** checks every one), and **Sign in** starts that CLI's sign-in: Copilot and
  Codex show a link and a code here (**Open link**, **Copy code**, **Cancel**), while Claude Code and
  Antigravity can only finish in Terminal on the Mac, which the row explains. Each row also says
  what the Mac's last update of that CLI did (or that it's updating, or what it waits for), and
  **Update now** runs the CLI's own update on the Mac right away. Older Macs say to
  update Cantrip. **GitHub on your Mac** says who the Mac's GitHub CLI is signed in as (**Sign In
  Again…**), or offers **Sign In…**, which runs GitHub's device sign-in in Cantrip Home, whose chat
  shows the code (it used to be in a tab's actions). Then Settings lists the MCP servers Cantrip on the Mac shares with every
  backend, as the Mac's Settings does: each server's state ("Credentials in Mac keychain", when
  a sign-in's token ends), **Connect** (**Retry** after a failed sign-in, with the Mac's reason), **Approve** for
  a sign-in waiting on you, and switches for the server and each backend, saved on the Mac at
  once. The Settings window asks the app for exactly these requests; it never sees the token.
  A tab's own switches are in the toolbar's **MCP Servers**.
- **Token kept out of reach.** Pairing tokens are encrypted with Windows' DPAPI for your
  account. The window's page never sees them; the app adds them to each request itself.

Requires Windows 10 or 11 (x64) and Cantrip v1.0-161 or later on the Mac with **Remote
control** on.

## Install

1. Download **CantripGateway-Setup-<version>-x64.exe** from the
   newest [Cantrip Gateway for Windows release](https://github.com/FlyingViet/cantrip/releases?q=gateway-windows-v&expanded=true)
   (or a newer build from the latest
   [Gateway Windows app workflow run](https://github.com/FlyingViet/cantrip/actions/workflows/gateway-windows.yml)
   Artifacts section).
2. Run it. The installer isn't code-signed yet, so Windows SmartScreen may say
   "Windows protected your PC": choose **More info**, then **Run anyway**.
3. Open **Cantrip Gateway** from the Start menu and pair it (below).

## Pair with your Mac

On the Mac, in Terminal:

```sh
cantrip pair --direct
```

It prints a `cantripagent://pair?...` link with the Mac's local address and current
encrypted port, its Tailscale HTTPS address and the token. In **Settings > Connection**,
paste it under **Pair with a Link** and choose **Use Link**, then **Add Server**. Or fill in
**Add Cantrip Remote** yourself:

| Field | What to enter |
| --- | --- |
| Pairing token | From Cantrip's **Settings > Remote control** on the Mac. |
| Direct address | The Mac's address and the encrypted port shown in Cantrip's **Settings > Remote control** (or `cantrip status`), e.g. `192.168.0.20:50310`. On Tailscale, the Mac's Tailscale IP works too. While that port is on Auto it changes whenever Cantrip restarts; set a fixed port there to keep this address working. |
| Tailscale URL | Optional. The Mac's Tailscale Serve address, used when the direct address can't be reached. |

**Test Connection** checks each route without saving. **Add Server** saves only if at least
one route reaches the Mac with that token; the first Mac you add connects right away.
Click a saved Mac to switch to it; right-click (or the trash button) removes it. Open
Settings any time with **Ctrl+,** or **More > Connection Settings…**.

The sidebar's footer shows the Mac's address on the route in use.

## Keyboard

| Keys | Does |
| --- | --- |
| Ctrl+1 / 2 / 3 | Chat, Tasks, Artifacts |
| Ctrl+B | Background |
| Ctrl+T | New tab |
| Ctrl+N | New message (Home chat) |
| Ctrl+; | Model Settings |
| Ctrl+Shift+V | Voice Mode |
| Ctrl+Shift+P | Pause or resume the agent |
| Ctrl+` | Show or hide the terminal |
| Up / Down, Ctrl+C | In the terminal: browse history, interrupt the running command |
| Ctrl+, | Settings |
| Enter / Shift+Enter | Send / new line |
| Up / Down, Tab, Enter, Esc | In the `/` command list: move, insert, choose (or send as typed when nothing is highlighted), dismiss |
| Alt+Up / Alt+Down | Move the focused tab in the sidebar |

## Troubleshooting

- **"refused the secure connection"**: the token doesn't match, or Cantrip on the Mac is
  older than v1.0-161. Copy the token again or update Cantrip.
- **"Couldn't reach … (ECONNREFUSED / timed out)"**: Cantrip isn't running, Remote control
  is off, the encrypted port changed (Auto), or the PC isn't on the Mac's network or
  tailnet.
- **More > Show Log File** opens `%APPDATA%\Cantrip Gateway\logs\gateway.log`. It records
  routes and connection errors only, never tokens or messages.

## Build from source

Requires Node.js 22 or later.

```sh
cd windows
npm ci
npm test           # pairing, routing, TLS-PSK, store and interface logic tests
npm start          # build and run (works on macOS too, for development)
npm run dist:win   # Windows x64 installer in release/ (run on Windows)
```

GitHub Actions builds the installer on Windows for every change under `windows/`
([workflow](../../../.github/workflows/gateway-windows.yml)). It also runs `scripts/psk-smoke.cjs`, which
checks that Electron's TLS library completes a real TLS-PSK request.

| Path | What |
| --- | --- |
| `src/main/main.ts` | Windows, the private `cantrip-host://mac/` scheme (serves the bundled interface and carries API calls to the Mac, adding the token), Settings IPC |
| `src/main/mcpBridge.ts` | The only MCP requests the Settings window may send (the list and its actions) |
| `src/main/backendsBridge.ts` | The only backend status requests the Settings window may send (the status, Check now, Sign in, Cancel, Update now) |
| `src/main/settingsBridge.ts` | The only Mac settings requests the Settings window may send (the list, changes, buttons, Keep, Undo), and keeping a replaced pairing token |
| `src/main/transport.ts` | HTTP over TLS-PSK (`ECDHE-PSK-CHACHA20-POLY1305`, identity `cantrip-remote-v1`, key SHA-256 of the token) and over HTTPS |
| `src/main/router.ts` | Route order and fallback; a send that may have reached the Mac is never repeated |
| `src/main/download.ts` | Artifact Save As: streams the Mac's file (or folder zip) to disk over either route, validates the page's request (an artifact ID only) and Windows-safe file names |
| `src/main/pairing.ts`, `store.ts` | Pairing link and address validation; saved Macs with DPAPI-encrypted tokens |
| `src/preload/` | The main window's and Settings window's bridges to the app |
| `src/gateway/` | The interface (Preact + TypeScript, bundled by `scripts/build-gateway.mjs`): `api/` (client and API types), `state/` (polling like the Mac's `CantripRemoteModel`, navigation), `ui/` (sidebar, toolbar, chat, Pip, Tasks, Artifacts, sheets, voice, the Mac's settings), `settings.tsx` |

Not on Windows: push alerts, widgets and Live Activities (iPhone features), the Home
Builds tab (iPhone install links), Touch ID before approvals, and finding the Mac
automatically on the network (enter its address or use a pairing link).

Not yet on the Windows host (its own local host, not a Mac's): model tiers and Smart tier
routing, so it has no routed or inherited model choice and no `cantrip tab model`; its tabs run
the model their backend's settings name, and a child tab copies its parent's model as is. Gateway
Windows connected to a Mac shows the Mac's "Pinned by you" or "Routed" line in Tab Settings.

## Not yet: the shared settings map

Cantrip Agent (iPhone and Duo) and the Mac's Home window share one settings map. Gateway Windows doesn't
have it yet; to match them it needs:

- A Settings window with a sidebar of the same pages (tabs so far, with the Mac's settings on
  them), opening on a status card (the Mac in use and its route, what new tabs run on, and the
  usage-limit backups), and an Appearance page.
- **Macs** as a linked-devices list (Active badge, last seen), a Mac's page with Re-enter
  Pairing Token, its addresses under Advanced and Remove, and a step-by-step **Pair a Mac**.
- **Models** with model tiers (`GET/POST /api/v1/model-tiers`), the usage-limit backups moved
  out of Model Settings, and Usage Limits.
- Per-tab Model Settings with **Auto (Mac default)** first, the tiers, the models grouped by tier
  with one-line descriptions, effort as a segmented control, context under Advanced, and changes
  that save at once.
- Standard File, View, Tab, Window and Help menus, and one More menu holding only the open
  tab's actions.
