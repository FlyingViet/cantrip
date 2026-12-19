# Cantrip Home Window (macOS, formerly Cantrip Gateway Mac)

Cantrip Home as a native macOS window: the same Home as the Cantrip Agent iPhone app
(Chat, Tasks, Spaces, Artifacts, Background, Specialist Agents, and every project tab),
sized for macOS and embedded directly inside **Cantrip.app** (`CantripHomeWindow.bundle`).

Live replies share Cantrip Agent's adaptive text pacing. Only the growing segment
animates, and Reduce Motion or VoiceOver shows updates without animation.

## Install

> **Standalone DMG retired:** `Cantrip.app` on macOS 26+ embeds this Home Window directly
> (`Contents/PlugIns/CantripHomeWindow.bundle`) and connects to both your local Mac (with
> no pairing) and any paired remote Mac. Install **Cantrip-X.Y.Z.dmg** from the
> [latest Cantrip release](https://github.com/FlyingViet/cantrip/releases/latest) instead.
> Historical standalone `CantripGatewayMac-*.dmg` builds stay under older releases on
> `FlyingViet/cantrip` and the archived [FlyingViet/CantripGatewayMac](https://github.com/FlyingViet/CantripGatewayMac/releases) repo.

On a Windows PC, use [Cantrip Gateway for Windows](windows/) (Home chat, project tabs,
Tasks and Artifacts over the same encrypted connection).

## How it shares the iOS app's logic

The iOS app lives next to this folder in [`Clients/CantripIOS`](../CantripIOS/). `project.yml`
compiles its `Sources/` and `Shared/`
directly, so pairing, LAN/Tailscale routing, history paging, sending, input requests,
tasks, artifacts, background runs, MCP Apps and voice all run the exact same code.

**Settings › Tools & Integrations › Connectors** uses the same directory, permission review,
account management and unsent Linear draft flow as [Cantrip Agent](../CantripIOS/README.md#settings).
The selected Mac handles sign-in. Existing MCP server and local model tool controls remain available.
The Swift module even has the iOS app's internal name, `Hermes`, so the shared logic test
suites run here unchanged.

Only Mac-specific code lives in this folder:

| Folder | What |
| --- | --- |
| `Sources/App` | App entry, window/menu commands, navigation state |
| `Sources/Home` | Home window: sidebar (Pip, sections, connection), chat, toolbar |
| `Sources/Settings` | Settings window: the shared pages (`../CantripIOS/Sources/Settings`) beside a sidebar, plus this Mac's local model tools |
| `Sources/Platform` | AppKit stand-ins for the UIKit/ActivityKit names the shared code uses, and the macOS image viewer |
| `Tests` | Mac tests; `project.yml` also runs the iOS app's shared logic suites |

The shared files need no Mac-specific knowledge beyond `#if os(iOS)` guards around
UIKit-only classes, which this folder replaces with AppKit versions of the same names.

## Build from source

Requires macOS 26, Xcode 26+ and XcodeGen (`brew install xcodegen`).

```sh
git clone https://github.com/FlyingViet/cantrip.git
cd cantrip
make home-window   # Build CantripHomeWindow.bundle embedded in Cantrip.app
cd Clients/CantripGatewayMac
make test          # Mac tests + the iOS app's shared logic suites
make build         # Debug build in build/Debug (test host & UI fixture runner)
```

Build output goes to `build/`. To keep it on another disk (a NAS, say), set
`CANTRIP_BUILD_ROOT` to a folder there: each checkout builds in its own folder below it, and
whenever that folder can't be written (the disk isn't mounted) the build falls back to `build/`.

Debug builds use the bundle ID `com.itzhoang.cantripgateway.mac.debug`, so test runs
never touch Cantrip's saved servers.

## Connect to Cantrip

Cantrip Gateway Mac is a client for [Cantrip](https://github.com/FlyingViet/cantrip), the
agent harness. Cantrip runs the agents and owns every tab, queue and Home task on the Mac
that does the work; this app pairs with it and shows those live sessions. It can run on
that same Mac or on another one.

**On the Mac running Cantrip:**

1. Install Cantrip ([quick start](https://github.com/FlyingViet/cantrip#quick-start)) and
   set up one AI backend.
2. Press **Option+Space**, open the **gear** and check **Remote control daemon**, then
   **Cantrip Home** (this app opens on Home).
3. Click **Copy pairing token**. It gives full control of that Mac's agents, so keep it
   private; **Regenerate** disconnects every paired client.

**In Cantrip Gateway Mac:** open **Settings (⌘,) › Macs › Pair a Mac**, paste the **Pairing
token**, fill in a route (the direct address and Tailscale only are under **Advanced**) and
click **Pair**. The first Mac you pair becomes the active one; switch to another from its page
in **Macs**. Or run `cantrip pair` on the host and open the `cantripagent://pair` link
it prints on this Mac: Cantrip Gateway shows the host and its routes and saves nothing until
you click **Pair**.

| Route | Use it when | What to enter |
|---|---|---|
| Local network | Both Macs are on the same network, or it's the same Mac | Nothing more. The app finds Cantrip with Bonjour, exactly like the iPhone app. |
| Tailscale Serve | Home and away | **Tailscale URL**, e.g. `https://your-mac.your-tailnet.ts.net`, after running `tailscale serve --bg http://127.0.0.1:8765` on the Cantrip Mac. Used first whenever it works. |
| Direct address | The Cantrip Mac can't run Tailscale (e.g. a work laptop) | Set **Direct port** (e.g. `8766`) in that Mac's Cantrip settings, then enter **Direct address** as `IP:port`, e.g. `192.168.0.152:8766`. Works wherever this Mac can route to that IP, such as through a home router's Tailscale subnet route. |

Every route is end-to-end encrypted with the pairing token. The connection code, host API
(including `/api/v1/acp/profiles` for generic Agent Client Protocol coding CLI profiles)
and capability checks are shared with the iPhone app; see
[Host API](../CantripIOS/README.md#host-api) in the Cantrip Agent README and
Cantrip's [remote-control guide](https://github.com/FlyingViet/cantrip/blob/main/docs/remote-control.md).
If a control shows an update notice, update and relaunch Cantrip on the host Mac.

## Using it

- **Tasks:** a task opens its records, and a record its details; each shows a back button at
  the top left, beside its title (⌘[ or Esc also goes back).
- **Views:** screens Home builds on request (`docs/views.md`) list above the tasks, pinned first.
- **Inspect Page:** web/localhost tabs and finished browser replies expose **Inspect Page** (toolbar,
  tab menu, or inline pill) to open Agent Chrome in read-only inspector mode with tap-to-pick DOM
  selection, scrubbed console/network errors, and one-tap **Attach to Prompt**.
  A view's screen draws its card across the window (tabs, tables, line and pie charts) with
  Refresh, Pin and Delete in the toolbar; its buttons ask before they run on the host. The same
  screens show in Cantrip's Home window. Debug builds draw a saved view with
  `-CantripUITestViewFixture /path/view.json`.
- **Sidebar:** Pip shows Home's mood. Below Pip are Chat, Tasks and Artifacts, with
  badges for questions waiting and running tasks, then **Tabs · N**: every project tab on
  the Mac with a spinner while it works (or a question mark while it waits for you), an idle
  dot otherwise, a gear and count while it has background tasks running, and how long ago it
  last ran. **+** (⌘T) starts a tab; drag to reorder;
  right-click for Model Settings, Start Fresh, Tools for This Tab, Rename, Lock, Move to
  Section, Move Up/Down and Close. With sections (made on any device), tabs show under collapsible headers, each
  with its own **+** and a right-click menu (Rename, New Tab Here, Move Up/Down, Delete, Edit
  Sections); drop a tab on a header to file it there, or drag a header onto another to reorder
  sections. **New Section** (last row) makes an empty section; deleting one with tabs asks
  first and moves its tabs back to Tabs. **Edit Sections** renames, reorders (drag or
  arrows), deletes and adds them.
  Collapsed sections still show working tabs. Child tabs sit indented under their parent
  with a branch mark and stay there until their work merges. The footer
  shows the connection.
- **Tabs:** selecting a tab shows its transcript and composer in place, with the cursor in the
  composer. The transcript opens at its latest message and stays there while the rest of it
  arrives (the Mac's refresh, images loading) and while a reply streams in, until you scroll up;
  scrolling back to the end (or **Latest**) follows again, also after older history has loaded.
  New messages never shrink the transcript above you, and a fast scroll to the end stays there. Typing while the sidebar list has
  focus goes to the composer instead of jumping to a tab by its first letter; the arrow keys
  still move through the list. The toolbar shows its
  name and **Working / Idle · folder**, with Stop, delivery (**Auto**) and **⋯** for the tab's
  actions, Resume, voice mode and **Back to Home**. ⌘1–⌘3 or any Home section returns.
  **Start Fresh** (also in the Tab menu) keeps the tab and its messages but starts the next
  prompt in a new model session; a repeated error offers it, and **Change Model**, in place.
- **Chat:** Return sends; Shift-Return or Option-Return adds a line, and ⌘/⌥-arrows move
  through the text as in any Mac text field. Drag images onto the chat to
  attach them, or press ⌘V in the message box with a copied screenshot, photo, video or
  Finder file (copied text still pastes as text). Questions from Cantrip appear above the composer.
- **Delete a message:** right-click a prompt or an error in Home's chat or a tab and choose
  **Delete Message** (beside **Copy**), then **Delete**. Cantrip removes it and the rest of its
  exchange (the prompt and its reply) from the tab's history, so the model doesn't have them
  anymore; it can't be undone. To delete a reply, delete its prompt: replies have no menu, so
  their text keeps the system's selection and right-click menu. Not while the tab works, and
  never on Start Fresh dividers, handoff results or child tab cards. Messages deleted on another
  device disappear here too. Needs a Cantrip host with `supportsDeleteMessage` (`POST …/delete-message`).
- **Save artifacts:** an artifact's **…** menu (or right-click) has **Save As…**, a Save panel
  opened in Downloads that writes the Mac's original file to disk as it arrives; artifacts in a
  folder also have **Save Folder as Zip…**. Files come only over the paired connection. Folder
  zips (and streaming) need a Cantrip host with `supportsDownloads` on its artifact list.
- **Slash commands:** type `/` in Home's or a tab's composer to list that tab's backend
  commands, custom commands and skills. Up/Down move the highlight (Return runs a command
  without arguments, or inserts one that takes an argument), Tab inserts, Escape hides the list
  for the current text; with nothing highlighted Return sends the text as typed. **/model** opens
  Model Settings. Needs a Cantrip host with `supportsBackendCommands`.
- **Mention a tab:** type `@` at the start of a word in Home's or a tab's composer to list the
  open tabs (filtered as you type; never private tabs, Home or the tab itself). Up/Down move the
  highlight, Return or Tab picks (Return doesn't send while the list shows), Escape hides it;
  a click picks too. The pick shows as `@Title` plus a removable chip, and goes to the Mac as
  that tab's ID, so Cantrip acts on exactly that tab. Sent mentions read **@Title** and open
  the tab when clicked. Needs a Cantrip host with `supportsTabMentions`. Shared with iOS (see
  [Cantrip Agent's README](../CantripIOS/README.md#mention-a-tab-with-)).
- **Terminal:** the toolbar's terminal button (or ⌃`) opens the tab's shell on the Mac under its
  conversation: the same persistent shell as the Cantrip panel's terminal mode, so `cd`, exports
  and history carry across devices, and the agent's own commands appear there too. Opening it puts
  the cursor on its command line; switching tabs puts it back in the composer. Type a line
  and press Return (while a command runs, the line goes to its input); Up/Down browse history,
  ⌃C interrupts, and the pane has Clear, Restart Shell and Close. Drag its top edge to resize.
  The button turns orange while a command runs with the pane hidden. Line-based, so full-screen
  programs such as `vim` or `top` don't work. Not in Private Local. Needs a Cantrip host with
  `supportsTerminal`.
- **Toolbar:** Background (⌘B, with the same running and needs-input badges as iOS; its list
  also has every tab's running background tasks under **In tabs** and the Mac's long jobs,
  builds taking turns and other long work, each with a bar of its steps, under **Jobs**),
  delivery mode and one **More** menu everywhere: the open tab's actions (or
  Home's Model Settings and Start Fresh, or the local model's settings), then Back to Home and
  Settings. Voice Mode opens from the composer's microphone (double-click it) or ⇧⌘V. Left of
  the buttons is the tab's title, its state and its folder (or what the agent is doing); the
  backend and context use are in the composer's model chip and Model Settings, not here. The
  text gives way to the buttons: the folder goes first, then the title is cut, and in a narrow
  window the labelled buttons show only their icons, so the buttons never move into the
  toolbar's **»** overflow menu.
- **Menus:** **File** has New Tab (⌘T) and New Message (⌘N). **View** has Chat, Tasks and
  Artifacts (⌘1–⌘3), Local Model on This Mac (⌘4), Background (⌘B), GitHub Builds (⇧⌘B),
  Toggle Terminal (⌃`). **Tab** has Model Settings… (⌘;), Start Fresh and Voice Mode (⇧⌘V).
  The app menu has Pause Agent (⇧⌘P) next to Settings…. **Window** and **Help** are the standard
  ones. The Dock icon's menu has New Message, New Tab, Background, Pause Agent and Settings….
- **No refresh button:** the window polls the Mac every 1.5 seconds while the tab you're
  viewing is working, has queued messages or the connection is down, every 5 seconds
  otherwise (15 behind other apps), and at once when it comes to the front.
- **Settings (⌘,):** the same pages as the iPhone app, beside a sidebar, in a window you can
  resize, under a status card with the **Pause Agent** switch (chat shows **Agent paused** with
  **Resume** while it's on): Macs, Models (model tiers, usage-limit backups, Usage Limits), Tools & sign-ins (GitHub sign-in for the Mac, the
  Mac's shared MCP servers, and this Mac's local model tools), Memory, Voice, Appearance (the
  mascot) and About & Updates (Update & rebuild Cantrip, Mac permissions). It reopens on the
  last page you used. Each page says who its settings change. Pages opened from a page show a
  back button at the top left, beside their title (⌘[ also goes back).
- **Weather cards:** a reply about the weather shows the forecast card the host built from
  Open-Meteo under its text, in the map card's container: whose location it is, now, the next 12
  hours and 10 days, or **Forecast unavailable** and why.
- **Location (off by default):** Settings › Location › Share location with messages sends this
  Mac's location with each message (When In Use only; rounded to about 1 km unless Precise
  location is on; one fix reused for up to 15 minutes), so weather and "near me" answers are for
  where this Mac is and name the place. It goes only to the paired Cantrip and isn't saved; while
  it's off, the host uses its own location and says so. Needs a Cantrip host with
  `supportsClientLocation`.

When a tab Home handed work to finishes, fails, stops or needs an answer, a result card in
the chat shows its outcome; **Open tab** opens that tab right in the window. When a failed
handoff's tab is resumed, the same card reads **Working in tab** again and then the resumed
run's outcome, with the earlier failure as a history line (*Failed 1:05 PM · resumed 1:20 PM*;
needs a host that sends `history`). Not on the Mac:
the iPhone's Builds tab (its OTA install links only work on iPhone), push alerts, widgets and
Live Activities. Tab ages and outcomes need Cantrip host e8e5c0b or later.

## Local model on this Mac (direct, not synced)

**On This Mac › Local Model** in the sidebar (⌘4) chats with a model served on the Mac
running Cantrip Gateway Mac, straight from the app. It works without a paired Cantrip, for
example on a laptop with [Ollama](https://ollama.com) or
[mlx-serve](https://github.com/ddalcu/mlx-serve) and no Cantrip host.

1. Start an Ollama-compatible server on this Mac (Ollama listens on `http://127.0.0.1:11434`).
2. Open **Local Model**, then **Set Up…** (or the sliders button in the toolbar).
3. Enter the server address, for example `http://127.0.0.1:11434`, or `http://127.0.0.1:11234`
   for `mlx-serve --serve --host 127.0.0.1`. Click **Load Models**, pick one, and **Save**.
4. Type in the composer. Return sends, Shift-Return or Option-Return adds a line, and the stop button ends a
   reply early.

The trade-off: this conversation exists only on this Mac. It doesn't go through Cantrip, it
isn't stored on the Cantrip host, and it doesn't sync to Cantrip Agent, the browser Remote or
your other Macs. The app saves it in `~/Library/Application Support/<bundle ID>/DirectLocal/`
(readable only by you) and the settings in its preferences. **Clear Conversation…** in the
toolbar's **⋯** menu deletes it.

It follows the same rules as Cantrip's Private Local tab:

- Plain HTTP only to `127.0.0.1`, `localhost` or `[::1]`; any other server needs HTTPS. No
  password, API key, cookie or other credential is ever sent, and redirects and proxies aren't
  followed.
- Only models the server reports as installed: names containing `cloud` and models with
  `remote_model` or `remote_host` are left out. Before each message the app asks `/api/show`
  and requires `general.architecture`, so a cloud alias never gets your text.
- No cloud fallback. If the server fails, the error appears in the chat (for example
  mlx-serve's "Not enough free memory to load model" when the Mac is short of memory).
- Context: 512 to 131072 tokens (default 8192). System prompt: up to 8000 characters. Older
  messages are dropped from what's sent once the conversation outgrows the context window.

The **Private Local** tab on your paired Cantrip is separate and unchanged: it runs on the
host Mac, syncs like any other tab and has no tools.

### Tools from MCP servers on this Mac

The local model can use tools from the MCP servers already set up for your coding agents on
this Mac: Copilot CLI's `~/.copilot/mcp-config.json`, then Claude Code's `~/.claude.json`
(the first file wins a name). Nothing is on until you turn it on:

1. In **Settings › Tools & sign-ins** (saved as you change it) or Local Model **Settings…**,
   under **Tools from MCP servers**, turn on a server. The app
   starts it once to list its tools.
2. Open the tools list to turn individual tools off, and choose **Ask First** (the default) or
   **Run Automatically** for each. Tools the server marks read-only run automatically. A
   config file's own `tools` list still limits what's offered.
3. **Save**, then ask for something that needs the tool, for example "summarize my latest
   10 emails" with the `apple-mail` server.

When the model calls a tool, the reply shows an approval card with the exact arguments:
**Allow Once**, **Always Allow** (switches that tool to Run Automatically) or **Deny** (the
model is told you declined). Each call and its result is kept under the reply's
**Intermediate steps**. The model can chain up to 8 rounds of calls per reply; Stop ends it.

- Only servers that run on this Mac (stdio) are used; remote HTTP servers are listed but
  can't be turned on. Commands resolve with your login shell's `PATH`, so `npx` and Homebrew
  tools work as in Terminal, and the config's `env`, `args` and `cwd` apply.
- Servers start when first needed and stop after 5 idle minutes or when the app quits.
- Tool descriptions are sent with every message, so they use context. Settings shows the
  estimate, for example about 1,900 tokens for apple-mail's 9 reading tools; Local Model won't
  send when turned-on tools would take more than 60% of the context window. Results are cut to
  about a third of the window, and earlier turns' results to 600 characters.
- Tools run with your access. A server that scripts another app (apple-mail drives Mail with
  AppleScript) makes macOS ask once whether Cantrip Gateway Mac may control that app.
- Tool lists are cached in the same `DirectLocal` folder (`mcp-tools.json`) and reloaded when a
  server's command changes.

To check the connection from Terminal without opening a window (nothing is saved):

```sh
"/Applications/Cantrip Gateway Mac.app/Contents/MacOS/Cantrip Gateway Mac" \
  --direct-local-check --url http://127.0.0.1:11434 [--model NAME] [--prompt "Say hi"]
```

It lists the server's local models, confirms the model, and with `--prompt` streams one reply.
`--mcp-check [--server NAME]` instead lists the MCP servers it found, starts each one that can
run here, lists its tools with their context cost and stops it, without calling any tool.

## Updating the shared code

The shared code is [`Clients/CantripIOS`](../CantripIOS/) in this repository, so there is
nothing to pull or bump: `project.yml` compiles it in place. After changing it, run
`make test` here and the iOS tests (see [Cantrip Agent's README](../CantripIOS/README.md#test)),
and commit the iOS and Mac sides together.

If a shared change adds UIKit-only code, wrap it in `#if os(iOS)`.
If the Mac needs that piece, add an AppKit equivalent under `Sources/Platform`.
