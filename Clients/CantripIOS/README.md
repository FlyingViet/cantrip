# Cantrip Agent — iOS client

Cantrip Agent (formerly AgentGateway) is the native iPhone, iPad and Apple Watch client for
[Cantrip](../../README.md), the agent harness on your Mac. This folder is `Clients/CantripIOS`
in the [FlyingViet/cantrip](https://github.com/FlyingViet/cantrip) monorepo. The Xcode
project, app scheme and target, test targets and Swift module keep the app's original
internal name, `Hermes`.

<img src="Sources/Assets.xcassets/AppIcon.appiconset/Icon-1024.png" width="128" alt="Cantrip: a pearl-violet C casting a golden spark" />

The app icon shares Cantrip's **C and golden spark** mark. Its opaque 1024px
source is [`Resources/CantripIcon.png`](../../Resources/CantripIcon.png) at the
repository root; regenerate it there with `make artwork`, then copy it to
`Sources/Assets.xcassets/AppIcon.appiconset/Icon-1024.png`. Do not add rounded
corners or transparent padding to the iOS asset; the system applies the mask.

- 🏠 **Cantrip Home** — your always-on Cantrip assistant, with **Chat**, **Tasks**,
  **Artifacts**, **Builds** and background runs
- 📡 **Every project tab** on your Mac in Home's drawer, with the same chat, dictation,
  hands-free voice and spoken replies; queues, sections and child tabs included
- **Live replies** show the first text immediately and spread bursts across display
  frames in the active reply only. Reduce Motion and VoiceOver bypass pacing.
- 💬 **Work stays on the Mac** — closing or suspending the app never stops a run; reopen it
  to catch up on status and replies
- 🎙️ **Voice** — on-device Parakeet dictation plus a full-screen, hands-free
  *listen → think → speak* voice mode
- ⚡ **`/` commands and skills** from the tab's backend, and **`@` mentions** that point a
  message at exactly one tab
- 🔘 **Action Button / Shortcuts / Siri** jump straight into voice mode
- ⌚ **Apple Watch** — speak to Cantrip Home from your wrist
- 📱 **iPhone Duo and iPad** — a navigation rail and sidebar where the screen has room
- 🔔 **Alerts, widget and Live Activity** for finished tabs and questions
- 🔑 **Your Mac, your pairing token** — nothing hardcoded; end-to-end encrypted on the local
  network (TLS-PSK) and over Tailscale (HTTPS)

> The app is a thin, secure client. The agents, tools, memory and skills live in Cantrip on
> **your** Mac; you pair the app with it and the app does the rest. To build it yourself,
> see [Build and run](#build-and-run).

---

## Connect to Cantrip

Cantrip on your Mac runs the agents (Claude Code, Copilot, Codex or a local model) and owns
every tab, queue, run journal and Home task, so work continues while the phone sleeps. The
app pairs with it, sends prompts and shows the live sessions.
[Cantrip's Mac Home window](../CantripGatewayMac/) compiles this
folder's code to do the same in a Mac window.

```
  Cantrip Agent (iPhone/iPad)                        Cantrip on your Mac (harness)
  Another Mac's Home window    ── pairing token ──►    Remote control API  /api/v1
                                  LAN: TLS-PSK          Cantrip Home + project tabs
                                  Tailscale Serve       queue · run journal · recovery
                                  Direct IP:port        Claude Code · Copilot · Codex · local
```

### 1. Enable Remote control on the Mac

1. Install Cantrip ([quick start](../../README.md#quick-start)) and
   set up one AI backend.
2. Press **Option+Space**, open the **gear** and check **Remote control daemon**.
3. Check **Cantrip Home** to use the app's Chat, Tasks and Artifacts screens. Cantrip must
   stay running for scheduled tasks.
4. Click **Copy pairing token** and move it to the phone privately. The token gives full
   control of that Mac's agents; **Regenerate** disconnects every paired client.

### 2. Pair the app

Open **Settings › Macs › Pair a Mac**. Paste the **Pairing token**, add a name if you like,
fill in the route below (the direct address and Tailscale only are under **Advanced**) and tap
**Pair**. The first Mac you pair becomes the active one; switch to another from its page in
**Macs**. Allow Local Network access when asked.

Or run `cantrip pair` on the host (handy on a headless Mac or a codespace) and scan its QR
code with the iPhone Camera, or open the link it prints on a Mac with Cantrip Gateway. The
app shows the host's name, routes and the token's last four characters, saves nothing until
you tap **Pair**, then adds and connects to the server like **Add Server**.

| Route | Use it when | What to enter |
|---|---|---|
| Local network | Phone and Mac are on the same network | Nothing more. The app finds the Mac with Bonjour (`_cantrip-remote._tcp`). |
| Tailscale Serve | Home and away | **Tailscale URL**, e.g. `https://your-mac.your-tailnet.ts.net`, after running `tailscale serve --bg http://127.0.0.1:8765` on the Mac. Used first whenever it works; LAN is the fallback unless **Tailscale only** is on. |
| Direct address | The Mac can't run Tailscale (e.g. a work laptop) | Set **Direct port** (e.g. `8766`) in that Mac's Cantrip settings, then enter **Direct address** as `IP:port`, e.g. `192.168.0.152:8766`. Works wherever the phone can route to that IP, such as through a router's Tailscale subnet route. |

Send a short prompt to confirm. The work runs on the Mac, not the phone.

**Settings › Models › Prompt efficiency › Adaptive Prompts (experimental)** adjusts
context for eligible requests without selecting another model. It's off by default
and shared by the Mac and its paired clients. Update Cantrip on the Mac if the
switch is unavailable. [How adaptive prompts work](../../docs/prompt-efficiency.md).

Optional, on the Mac:

- **Push alerts** for finished tabs and questions need an APNs key in
  `~/.config/Cantrip/apns.json`; see
  [push setup](../../docs/remote-control.md#cantrip-agent-completion-notifications).
- **View Mac** needs **Allow paired clients to view and control this Mac** checked in
  Cantrip, plus Screen Recording (and Accessibility for control).
- The **Builds** tab lists over-the-air installs published to `~/Sites/ota`; see
  [Cantrip Home](../../docs/cantrip-home.md#builds).

### Host API

The app uses Cantrip's authenticated REST API under `/api/v1/`, sending
`Authorization: Bearer <pairing token>` with every request. Over Tailscale, Serve proxies
HTTPS to Cantrip's loopback port (default 8765). On the local-network and direct-address
routes, the same HTTP requests run inside TLS 1.2 with a pre-shared key (SHA-256 of the
pairing token, identity `cantrip-remote-v1`), so they're end-to-end encrypted without
certificates. See `CantripRemoteAPI` and `CantripLANProtocol` in
[`Sources/CantripRemote.swift`](Sources/CantripRemote.swift).

`cantrip pair` prints a pairing link (percent-encoded values):

```
cantripagent://pair?v=1&name=<label>&token=<token>[&url=<https base URL>][&direct=<host:port>][&tailscaleOnly=1]
```

`token` (32-128 base64url characters) is required; `url` and `direct` follow the Tailscale URL
and direct address rules above, and `tailscaleOnly=1` needs a `url`. With neither, the app finds
the host on the local network. A newer `v` asks the user to update the app. See
`CantripPairingLink` in [`Sources/CantripPairing.swift`](Sources/CantripPairing.swift).

| Endpoint | Used for |
|---|---|
| `GET /api/v1/sessions`, `GET /api/v1/sessions/{id}` | Tab list; a tab's transcript, status, queue and capability flags |
| `GET /api/v1/mascot?revision={revision}` | Optional private mascot: session lists advertise `privateMascotRevision` (SHA-256, or null) and a `privateMascotError` if the pack needs repair. Returns `{version: 1, revision, sparkX, sparkY, portrait, blink}`; images are base64 PNGs, square, matching dimensions, at most 1024 pixels and 2 MB each. `404` absent, `409` changed. Authenticated, no-store; clients keep artwork in memory for the selected Mac only. See [personal mascots](../../docs/cantrip-home.md#personal-mascot) |
| `GET /api/v1/mascots`, `GET /api/v1/mascots/{id}`, `PUT /api/v1/mascots/profile`, `POST /api/v1/mascots/generate`, `POST /api/v1/mascots/import`, `POST /api/v1/mascots`, `DELETE /api/v1/mascots/{id}` | Unified host-synced mascot catalog & profile (`name`, `activeMascotID`, `revision`) shared across Cantrip clients, Familiar, Gateways, Web, and Apple Watch without app reinstalls. Session lists advertise `mascotProfile` and `mascotCatalogRevision`; `/api/v1/voice/config` and `/api/v1/voice/mascots[/{id}|/profile]` expose P-256 signed Watch sync over both Tailscale and `:8799` Funnel (read/select/rename only). `POST /api/v1/mascots/generate` uses AI bespoke 6-state SVG generation + headless WebKit transparent PNG rasterization (with style selector `auto`/`chibi`/`pixel`/`cyberpunk`/`retro`/`anime`/`plush`/`minimal` and instant vector fallback via `mode: "instant"`); `POST /api/v1/mascots/import` imports any PNG/JPEG/HEIC/WebP with optional Vision foreground cutout (`removeBackground`) into a framed transparent sprite pack. Stored privately under `~/Library/Application Support/Cantrip/Mascots/` (`?maxDim=` downscales for Watch) |
| `POST /api/v1/sessions/{id}/messages` | Send; `mode` is `auto` (default), `queue`, `interrupt` (Redirect) or `inject`. With Settings › Location on, `location: {latitude, longitude, label, accuracy, precise, timeZone, age, device}` (coarse fixes rounded to 0.01°); the Mac adds a note for that message only and reports `supportsClientLocation` on sessions; a malformed `location` is `400` |
| `DELETE /api/v1/sessions/{id}/queue/{promptID}`, `POST …/queue/{promptID}/send` | Remove a queued prompt, or Send now |
| `POST /api/v1/sessions/{id}/queue/{promptID}/fork`, `POST …/children/{childID}/{action}` | Child tabs (`supportsChildTabs`): run a queued prompt in a child tab (`{session, childID}`; `409` with the reason when it can't), and a child card's actions (`open`, `requeue`, `discard`, `resolve`, `keepParent`, `keepChild`, `leave`, `retry`, `merge`); queued prompts carry `plan` (`supportsQueuePlans`), children `parentID` and `child`, the parent's card message `childResult` |
| `/api/v1/sessions/{id}/input` | Answer approvals, questions and secure input |
| `/api/v1/sessions/{id}/metadata`, `…/move`, `…/model-settings` | Rename, lock and file in a section (`sectionID`), reorder, per-tab backend and model settings |
| `/api/v1/sections`, `/api/v1/sections/{id}` | Tab sections: list, add (`name`), rename or reorder (`PATCH name/position`), delete; only when the list has `supportsTabSections` |
| `POST /api/v1/sessions/{id}/start-fresh` | Start Fresh (no body): the next prompt starts a new model session, history stays; `409` while the tab is busy or for Cantrip Home |
| `POST /api/v1/sessions/{id}/resume` | Without a body, resumes the tab's paused run (`canResume`). With `{"messageID"}` (`supportsContinueFromMessage`), continues the failed run whose error row is in `continuableMessageIDs`; `409` with the reason while the tab works, while the Mac is offline, or when the row no longer offers it |
| `POST /api/v1/sessions/{id}/delete-message` | Delete Message (`supportsDeleteMessage`): `{"messageID"}` deletes the whole exchange that message belongs to (the prompt and its replies) from the tab's history and the model's context, and returns the tab's (paged) snapshot. `400` for a bad body, `404` when the message is no longer in the conversation, `409` while the tab works. Works in every tab, Cantrip Home's chat and Private Local |
| `GET /api/v1/sessions/{id}/commands` | The tab's (or Home's) backend slash commands, custom commands and skills for `/` suggestions; called only when the snapshot has `supportsBackendCommands` |
| (fields) `supportsTabMentions`, `mentionable` | `@` suggestions in that composer; which tabs may be suggested. Picked tabs travel in the message text as `@[Title](cantrip-tab:<UUID>)` |
| `/api/v1/home`, `/api/v1/home/tasks`, `/api/v1/home/artifacts`, `/api/v1/home/builds` | Cantrip Home; tasks and artifacts take `?revision=` and reply `{"unchanged":true}` while nothing changed |
| `GET /api/v1/home/artifacts/{id}/file`, `GET /api/v1/home/artifacts/{id}/folder` | Save / Share (`supportsDownloads` on the artifact list): the registered artifact's original bytes, or an uncompressed zip of every registered artifact in its top-level folder, streamed as an attachment with `Content-Length` and the file name in `Content-Disposition` (`filename*` UTF-8). Never gzipped; `404` for an unknown artifact or, for `folder`, one at the top level. Clients write the body straight to disk on both routes |
| `GET /api/v1/home/views[?revision=]`, `GET`/`DELETE /api/v1/home/views/{id}`, `POST …/{id}/refresh`, `POST …/{id}/pin`, `POST …/{id}/actions/{action}` | Views (`supportsViews` in the tasks snapshot; `docs/views.md`): the list (or `{"unchanged":true}`), a view's summary and resolved card with `refreshAfter`, a refresh (waits up to 20 s, so the app allows 35 s), pin state, delete, and a confirmed button (`{"confirmed":true}`). Each change is sent once, on the route where the views list just confirmed the view still exists |
| `GET /api/v1/home/upcoming[?revision=]`, `POST /api/v1/home/upcoming/cancel`, `POST /api/v1/home/upcoming/resume` | Tasks → Upcoming (`docs/cantrip-home.md` "Upcoming"): everything set to run later as `{items, revision}` (or `{"unchanged":true}`), read with the Tasks poll only while a Tasks screen shows; each item's `nextRunAt` is Unix seconds. Cancel and resume post `{"id"}` once and answer the new list with a `message`. Older hosts `404` and the section stays hidden |
| `/api/v1/notifications`, `/api/v1/live-status` | Push registration, widget and Live Activity |
| `/api/v1/memory`, `/api/v1/copilot/usage`, `/api/v1/mac-access`, `/api/v1/desktop/*` | Memory browser, usage limits (Copilot at the top level, Claude Code under `claude`, plus `activeBackend`), View Mac |
| `GET/POST /api/v1/model-tiers` | **Settings › Models › Model tiers** (Mac-wide): `{tiers, backends: [{id, label, models: [{id, label, efforts, price}], cells: [{tier, label, choices: [{model, effort, label, offered, price}], isDefault, model, effort, note}]}], revision}`. A cell's page reorders, removes and adds models and sets each one's effort; each change POSTs `{revision, backend, tier, choices: [{model, effort}]}`, and **Use Cantrip's Defaults** `{revision, backend, tier, reset: true}`. `supportsModelTiers` on session lists; older hosts `404` and the section says to update the Mac |
| `GET/POST /api/v1/settings` | The Mac's own settings in **Settings** (Macs, Models, Tools & sign-ins, Home & tabs, Memory, About & Updates): `{version, revision, mac, local, pages: [{id, title, sections: [{id, title, footer, link, summary, fields: [{key, type, label, help, value \| isSet, choices, min, max, step, unit, format, placeholder, zeroLabel, visibleWhen, readOnly, readOnlyReason, guarded, destructive, confirmation, multiline, maxLength, tone}]}]}], pending}`. Each control saves with POST `{revision, changes: {key: value}}` (`409` stale with `settings`, `422` with per-key `fields`); buttons POST `{action}` and show `result.message`/`copy`; a guarded change (`pending`) shows Keep/Undo and POSTs `{keep}` or `{revert}`, and **Replace Pairing Token**'s `result.pairingToken` is saved first. Reloads when the session list's `settingsRevision` moves. `supportsSettings` on session lists; older hosts `404` and the sections stay hidden. In a [cluster](../../docs/cluster.md) sections and fields also carry `scopeLabel`, Macs is **Devices**, `?device=ID` is another member's own settings, and a field with `signed` is approved in a sheet with this device's Secure Enclave key (Face ID): `approval: {signerId, code, signature, also}` beside `action`, or `approvals: {key: approval}` beside `changes` |
| `GET/POST /api/v1/usage-fallback` | Usage-limit backups in **Settings › Models** (Mac-wide): `{backends, entries, backend, primary, choices, primaryChoice, limited, limitedModels, revision}`; the section lists the backups in order (each entry's `label`, and "at its limit until" its `limitedUntilLabel`) with **Add a backup**, up/down and **Remove**, plus **Model** and **Effort** menus from `choices[].models` for backends that have them. A backend can be listed again with another model, the Mac's own too (`primaryChoice`): Add offers "<Backend> with another model" while one of its models (`""` = `defaultModelID`) is free, and each row's Model menu leaves out models the backend's other backups (or the Mac itself) run. Rows are edited by position and each change saves right away with POST `{revision, entries}` (the whole chain: each backup's `backend`, `model`, `effort`; a `400` says why, e.g. a duplicate), or `{revision, resetLimits: true}` for **Try every backend again** (whole backends in `limited`, model quotas in `limitedModels`). Macs that send no `limitedModels` list each backend once; Macs that send no `entries` get `{revision, backends}`, and Macs from before the chain send no `backends`: one backup, set with `{revision, backend}` (`""` = off). `supportsUsageFallback` on session lists; older hosts `404` and the section stays hidden |
| `GET /api/v1/skills` | Skills & Rules (Mac-wide): `{library, backends, skills, rules, drift, driftCheckedAt, checking}`; each skill has `name`, `description`, `enabled`, the `backends` that see it and `problems`; each rule `folder`, `lines` and optional `mirror`; each drift finding `path` and `problem`. `driftCheckedAt` (ISO 8601) is absent or `null` until the check has run. Older hosts `404` and the sheet says to update Cantrip on the Mac |
| `POST /api/v1/skills` | `{"action":"setEnabled","name","enabled"}` (on or off for every backend), `{"action":"sync"}` (relink; the reply adds `messages`) or `{"action":"check"}` (starts the drift check; poll `GET` every ~2 s while `checking`). Replies with the same payload as `GET`; a `400 {"error"}` is shown as written and not retried |
| `GET /api/v1/backends` | Settings › Tools & sign-ins › Backends: `{backends, checkInterval, revision}`, one entry per agent CLI (`copilot`, `claude`, `antigravity`, `codex`) with `name`, `state` (`ready`, `signedOut`, `outOfQuota`, `notInstalled`, `unknown`), `summary`, optional `path`, `version`, `signedIn`, `account`, `authMethod`, `plan`, `quota` (`[{name, usedPercent, resetsAt}]`), `limitedUntil`, `lastSuccessAt`, `lastAuthError {message, at}`, `checkedAt`, `problem`, plus `checking`, `unavailable` (routing skips it) and `signIn {mode: deviceCode|pasteCode|terminal, command, hint, url?, code?, startedAt?, message?, codeEntry?: starting|waiting|checking, offersTerminal?}`; plus `github {state: signedIn|needsSignIn|signedOut|notInstalled|unknown, host, login?, scopes, accounts [{login, active, valid?, scopes}], checkedAt?, checking}` for the Mac's GitHub CLI (absent from older hosts, which Settings doesn't read as signed out). Never a token. Checks run on launch, every 30 min and after a sign-in error; poll every ~8 s, ~1.5 s while `checking` or a sign-in is pending. Older hosts `404` |
| `POST /api/v1/backends` | `{"action":"check"}` (all, GitHub included) or `{"action":"check","id"}` (`"github"`: just the GitHub sign-in), `{"action":"signIn","id"}` (Copilot and Codex start their device sign-in, whose `url` and `code` appear in later reads; Claude Code and Antigravity take `"method":"code"` for a link and a pasted code, or `"method":"terminal"`, also the default, for Terminal on the Mac), `{"action":"submitSignInCode","id","code"}` (the code the link's page shows; never sent back; `409` when none is waited for) and `{"action":"cancelSignIn","id"}`. Replies with the `GET` payload, plus `message` for sign-in actions. A backend that goes signed out or out of quota sends one push (`kind: backendStatus`, opens Backends) and one more when it's back |
| `GET/POST /api/v1/acp/profiles` | Settings › Models › ACP Agents (Mac-wide): manages generic Agent Client Protocol (JSON-RPC 2.0 over stdio) agent profiles stored in `~/Library/Application Support/Cantrip/acp-profiles.json` (`0600`). `GET` returns `{defaultProfileID, profiles: [{id, name, executable, arguments, workingDirectory?, envKeys, presetID?, enabled, available, resolvedExecutable?, commandSummary}], presets: [{id, name, executable, arguments, installHint, installed, resolvedExecutable?}], message?}` — secret env values are never echoed back, only key names (`envKeys`). `POST` accepts `{"action":"detect"}`, `{"action":"setDefault","id"}`, `{"action":"delete","id"}`, or `{"action":"upsert","profile":{id?, name, executable, arguments, workingDirectory?, environment?, removeEnvKeys?, presetID?, enabled?},"setDefault"?}` (hidden env secrets are preserved only when `executable` and `arguments` are unchanged, and cleared on binary/arg identity changes). Older hosts `404` and Settings shows an Update Mac notice |
| `GET /api/v1/voice/vocabulary` | Dictation names: project, tab, note, task and tracker terms plus the busiest people (handles, optional names); older hosts reply `404` and the app falls back to tab and task titles |
| `GET /api/v1/link-previews/image`, `GET /api/v1/map-tile` | Rich cards on assistant messages (`linkPreviews`, `placeCard`): cached Open Graph preview images and site icons (`?id=`) and OpenStreetMap raster tiles (`?z=&x=&y=`) |

Responses of 4 KB or more come gzip-compressed when the request sends
`Accept-Encoding: gzip`: URLSession does this on the Tailscale route, and `CantripLANRequest`
requests and decodes it ([`Sources/CantripGzip.swift`](Sources/CantripGzip.swift)) on the
local-network route. The app polls every 1.5 s while the tab on screen (or Home) is working
and every 5 s otherwise; the Mac's Home window slows to 15 s while another app is frontmost.

New features are gated by capability flags in session snapshots (for example
`supportsQueueSendNow`, `supportsTabReordering` or `supportsStartFresh`), so an older Mac
shows an update notice instead of failing. Snapshots may also carry `repeatedErrorMessageID`,
the latest error when it repeats the one before it; that error row offers **Start Fresh** and
**Change Model**. `continuableMessageIDs` lists the error rows that offer **Continue**. A message also
shows why the turn ended when it wasn't a normal finish (**Usage limit reached**, **Timed out**, **Stopped**, …; the Mac's `turnEnd`), next to the
backend's own message.
`deletedMessageIDs` lists messages deleted from the tab (on any device); the app drops them from
every page it holds, including older pages it loaded. A message with role `freshStart` is Cantrip's Start Fresh divider, never a
model reply. When an app feature needs a newer host, update and relaunch Cantrip on
the Mac. Sends are never replayed automatically after a connection failure. The full
reference is Cantrip's
[remote-control guide](../../docs/remote-control.md).

## Cantrip tabs (inside Cantrip Home)

Cantrip Home is the front door: there is no separate Remote lane. Your Mac's project tabs
live in Home's **tab drawer**: tap the top-left **Tabs** button (its badge counts working
tabs, or shows **?** while a tab or background job waits for you) or swipe right from the
left edge. The drawer is the app's one left menu, the same on iPhone, iPad, and every iPhone Duo
pose: Pip with **Cantrip Home** at the top (tap Pip to customize it; the magnifying glass beside it
searches tabs), Home's **Chat**, **Tasks**, **Artifacts** and **Builds**, a **Background jobs** row (scheduled and automated runs, every tab's background tasks, and your Mac's long jobs: builds taking turns and other long work, each with a bar of its steps and the one it's on),
then every tab under its section's header (each with **+** for a new tab there and **…**), one line
each with a spinner while it works, "2 in background" while it has background tasks running, and
how long ago it last ran, then the open chat's **Skills**. Touch and hold a tab, then drag, to
reorder it (no handles; not while searching); a still hold opens Rename, Lock, Move, Model
Settings, Start Fresh, Tools for This Tab and Close. A connection line sits at the bottom, with the
**Settings** gear on iPhone and iPad (an iPhone Duo's bar has its own).

A tab opens full screen with **‹ Home** on the left, its name and **Working / Idle** state in
the center, and a **⋯** menu on the right: **All Tabs**, the tab's actions, delivery mode,
usage limits, Resume, voice mode and the Mac menu items. Stop, queued prompts, input
requests, attachments, per-tab models and history paging work as before. **‹ Home** or a
right swipe from the left edge returns to Home. The swipe drags the tab with your finger over
Home, like a navigation back swipe: let go past about a third of the width (or flick) to
finish, or earlier to stay in the tab. A swipe that starts on a link, card or card button only
opens the drawer or goes back; links and cards open on a tap. Home shows its latest look until its conversation has
reloaded; with Reduce Motion, **‹ Home** switches without sliding. A handoff's result card shows its latest
run: when a failed handoff's tab is resumed it reads **Working in tab** again, then the resumed run's outcome,
with the earlier failure as a history line under it (*Failed 1:05 PM · resumed 1:20 PM*). Handoff cards' **Open tab**, a tab's push
notification and the Tabs widget open the tab the same way. On an iPhone Duo, folded or
unfolded, a tab has no **‹ Home**: the right swipe from the left edge, or **Tabs** in the side bar
when folded (the sidebar button when unfolded), brings out the tab list instead, so you
can switch straight to another tab or to one of Cantrip Home's sections, pinned at the top. Tab ages and outcomes need
Cantrip host e8e5c0b or later; older hosts show names and live status only.

The composer mic is **push-to-talk dictation**: recording starts on touch-down,
and releasing a hold finishes at once (no end-of-speech wait). A quick **tap**
starts hands-off dictation; tap again to finish. The text lands in the composer
for editing instead of being sent, and the mic stays beside Send so you can keep
dictating. **Double-tap** the mic to open full-screen **continuous voice mode**
and talk hands-free through the *listen → think → speak* loop. Close voice mode
to end the loop. This works in Cantrip Home and every tab, and VoiceOver
offers a **Continuous voice mode** action on the mic.

With Reduce Motion enabled the drawer's spinners stay still; VoiceOver announces each tab's
state, latest line and age. The **Auto** delivery dropdown is in the tab's **⋯** menu;
choose a manual mode there for a one-message override.

The connected-server indicator sits at the left end of the antenna/usage row,
with Auto beside usage. On narrow screens the server name collapses to a
computer/status icon; tap it for the full server name and connection state.
There is no refresh button: the app polls the Mac every 1.5 seconds while the
tab you're viewing is working, has queued messages or the connection is down,
every 5 seconds otherwise, and at once when it comes to the front. Session
status and errors remain below the header when present; **Retry conversation**
reloads one that failed to load.

While the selected tab is working, a compact red **Stop** icon is visible inside
the right side of the message composer, beside Send/microphone. Send remains
available for queued prompts; there is no need to open a menu to stop. It stops
the prompt on the Mac and clears that tab's queued prompts, without deleting
the tab or its conversation. Locked tabs can still be stopped. The button
shows a spinner while the request is pending and is disabled when
disconnected or another request is in flight. A failed request is shown in
the Remote error banner; it is never automatically retried.

Tap the **stacked-tabs icon at the top left** or swipe right from the **left edge**
to open the Cantrip **Tabs** drawer; **Settings** is the gear in its footer, beside the
connection line. The **hamburger menu is at the top right**. On an iPhone Duo these controls
share one side bar instead (see [Adaptive layouts and iPhone Duo](#adaptive-layouts-and-iphone-duo)):
**Tabs** (or the sidebar toggle), the **Settings gear**, **View Mac** and the **white hamburger
menu**; Home's Chat, Tasks, Artifacts and Builds are in the left menu.
The hamburger stays white when paused, with a small orange pause badge. Select a
tab to return to chat; swipe left anywhere over the drawer or its backdrop, or tap outside, to
dismiss it without changing tabs. The drawer shows the selected tab, activity, and locks, with
**+** for a new tab on each section's header. Opening it dismisses the
keyboard without clearing your draft. Stop and the circled **+** attachment icon
retain 44-point tap targets. New Tab and tab actions live in the
drawer rather than duplicate top-bar buttons. Resume (when available) remains
in the tab's hamburger menu.

The hamburger menu holds only this tab's actions, in labeled sections: **Model &
conversation** (Model Settings, Start Fresh, Tools for This Tab, Delivery, Resume),
**Tab** (Rename, Lock, Move to Section, Move Up/Down) and Close Tab. Voice Mode opens from
the composer's microphone (double-tap it, or its VoiceOver action). **Pause Agent**, Memory, Usage Limits, the mascot, **Update & rebuild Cantrip**, **Mac
permissions** (View Mac is the display icon in the header) and **Skills & Rules** are in Settings; Builds and Background jobs are in Home and the
Tabs drawer.

### Settings

**Tools & Integrations › Connectors** lets you search the Mac’s directory locally, discover
recommended apps and add accounts. Load the MCP Registry or Composio explicitly. Set up
Composio’s key in **Launcher Settings › Connectors** on the Mac, never in a message or
connector URL. Custom connectors require a trusted public HTTPS endpoint. With MCP sharing on,
review the service, name the account, choose read-only where available, and select Home,
project tabs or individual agents. Agent tool policies still apply. For Composio, Cantrip
enforces read-only based on the catalog; the provider may grant broader access. Finish sign-in
and review requested permissions in your Mac browser. Under **Connected**, manage access,
reconnect after changing access mode, or
disconnect a single account. **Advanced · MCP Servers** retains individual backend switches.
Older Macs can keep using their existing MCP controls.

Sending a draft about Linear issues opens a local review before sending. The message and
attachments stay in the composer while you connect. Choose **Send Original Message** once
ready, explicitly send without connecting, or cancel to keep editing. Signing in never sends
the draft automatically.

Settings opens on a status card (the Mac in use and how this device reaches it, what new
tabs run on, and the usage-limit backups) with the **Pause Agent** switch under it: while
it's on, this device sends nothing, on any tab, and chat shows **Agent paused** with
**Resume** in place of the composer (the menu icon keeps an orange pause badge). Then the
same pages as the Mac's Home window:

| Page | What's there |
|---|---|
| Macs | Each paired Mac with an **Active** badge and when this device last reached it. A Mac's page has **Use This Mac**, **Re-enter Pairing Token**, its addresses under **Advanced**, and **Remove Mac…**. **Pair a Mac** walks through pairing. |
| Models | What new tabs run (read-only; change it on the Mac), **Model tiers** (each backend's models for Fast, Standard and Deep, with Copilot's prices), the **Usage-limit backups** and **Usage Limits**. |
| Tools & sign-ins | **GitHub on your Mac**: who the Mac's GitHub CLI is signed in as ("Signed in as …", with a quieter **Sign In Again…**), or why it isn't; **Sign In…** runs GitHub's device sign-in for the Mac's GitHub CLI in Cantrip Home, whose chat shows the code to enter at github.com (it was **Sign in to GitHub on Mac** in a tab's menu). Then the Mac's shared MCP servers, in the same words as Cantrip's own Settings: each row shows its state (including "Credentials in Mac keychain" and when a sign-in's token ends), which backends use it, and **Connect** (**Retry** after a failed sign-in, with the Mac's reason); a row opens its sign-in and per-backend switches. the Mac's Home window shows the switches in each row, as Cantrip does. Clients see state and send actions; credentials stay on the Mac. |
| Memory | The Mac's memory files, read-only. |
| Voice | Speech recognition, dictation vocabulary, the reply voice and the pause before sending. |
| Location | **Share location with messages** (off by default) and **Precise location**. While on, each message you send carries this device's location (rounded to about 1 km unless Precise is on), a place name and its time zone, so weather and "near me" answers are for where you are; the Mac tells the model to use it and name the place. While off, the Mac's own location stands in and the reply says so. When In Use permission only: one fix when you send, reused for up to 15 minutes, never in the background. It goes only to the paired Mac with that message and isn't saved in Cantrip's memory, the conversation or its logs. **Current location** shows the place it would send. |
| Notifications | Completion and input alerts, the widget and the Live Activity. |
| Appearance | The mascot and **Show reasoning steps**. |
| About & Updates | This app's version, **Update & rebuild Cantrip**, **Mac permissions** and **Skills & Rules**. |

Each page says who its settings change: **This device**, **All tabs on <Mac>** or, in a
tab's Model Settings, **This tab**. Changes save as you make them. On an unfolded iPhone Duo
the list and the open page sit side by side and the last page opened comes back; folded,
the page shows alone with its back button.

In regular-width iPad layouts, **Tabs** becomes a native sidebar beside the chat.
Selecting, creating, or renaming a tab leaves this sidebar open; **Close tabs**
hides it, and the menu's **Tabs** action brings it back. Other iPhone layouts (and an unfolded Duo with its sidebar closed) and compact iPad windows retain
the left-edge drawer. Resizing uses the same
detail navigation hierarchy, preserving the composer and conversation rather
than rebuilding them. Tab switching remains disabled during sends and image
imports.

Touch and hold a drawer row to **Rename Tab**, **Lock Tab** / **Unlock Tab**, or
**Close Session** (delete the tab). A regular tap selects the tab. Each row's
**...** menu also keeps these actions.
To reorder tabs, drag a row's **three-line handle** to its new position, or use
**Move Tab Up** / **Move Tab Down** in its actions menu. This works in both the
compact drawer and the wide sidebar, including locked or working tabs, without
switching the selected conversation or clearing the draft. The native list
slides neighboring tabs out of the way and scrolls at its edges while dragging.
The drawer stays open after a drop, showing the new order while it saves.
Failed moves restore the previous order and show the error inside the tab panel.
Order is saved on
the host Mac, survives its restart, and syncs to Cantrip and other Remote clients.
Update and reopen the host first: these controls require `supportsTabReordering`.

Tabs can also be grouped into sections, like Slack's sidebar. Touch and hold a tab and
choose **Move to Section** (or **New Section**); a section header's **⋯** (or touch and hold)
has Rename, New Tab Here, Move Up/Down, Delete and **Edit Sections**, which lists every
section to drag into order (touch and hold), rename (tap), delete (swipe) or add. **New Section** at the end of the
tab list makes an empty section that stays until you delete it. Deleting a section with tabs
asks first; its tabs move back to Tabs and stay open. Tap a header to collapse it; a collapsed
section still shows the open tab and tabs that are working or waiting for you. The Mac keeps
the sections, names and order (every device shows the same ones); collapsing is per device.
Dragging a tab onto another section's tabs or header moves it there; dragging a section's
header onto another reorders sections. Needs an updated Mac (`supportsTabSections`).
Moves use an authenticated read-only preflight and a single write; an uncertain
write is not replayed automatically.

Names and locks
are saved on the host Mac and sync with local
Cantrip, other Macs' Remote views, and browser clients. A lock icon marks
protected tabs; unlock before closing a session.
Sending, stopping/resuming work, and queue removal remain available.
These controls require the host's `supportsTabMetadata` capability; update
and reopen Cantrip first.

When prompts are waiting, a **Queued messages** card above the composer shows
the count and next prompt. Tap it to read the full queue in execution order;
it refreshes with the session and clears as prompts start. This includes
prompts queued on the Mac or another device. Queue contents require the
matching Cantrip host update and relaunch; older hosts show the count and an
explicit update notice instead.

Use a queued prompt's **trash button**, or swipe left and tap **Remove**, to
remove it from the Mac's queue without stopping the current task. Removal
requires an updated, relaunched Cantrip host. Controls are disabled while
disconnected or a request is pending; the queue changes only after the Mac
confirms removal. If the prompt has already started, it is not cancelled.

To push a queued prompt through without waiting, tap **Send now** on the
Queued messages card (it sends the next prompt), or use a prompt's arrow
button or swipe right in the queue. The Mac delivers it into the current turn
right away; a step it was waiting on, such as a watcher, moves to the
background and keeps running, as do background agents. An idle tab simply
starts the prompt. Hosts that cannot steer the current turn redirect instead.
Send now requires the host's `supportsQueueSendNow` capability; if the prompt
has already started or been removed, or the Mac is waiting on an answer, the
Mac's reason is shown and nothing else changes.

**Child tabs.** While a tab works, each queued prompt shows the Mac's suggested
plan (*Independent: can run in a child tab*, *Batched: same tab-list code*,
*Waits: releases run one at a time*, …). The branch button on a prompt, or a
right swipe, runs it now in a **child tab**: its own tab under this one, on its
own git branch, that merges back into this tab's branch when it's done. With
Auto delivery, the Mac starts independent ones on its own when their files
don't overlap this tab's work; their card says *Started automatically*, and
**Run in this tab instead** (while the child works) stops it and puts the
request back at the front of this tab's queue. Child
tabs are indented under their parent with a branch mark and can't be dragged
away; open one to watch or steer it (its banner names the parent and branch,
with **Open Parent**). The parent shows one card per child: tap its tag for the
request, the child's replies and the files it changed; the card shows the
summary and state (Working, Merged into main · 4 files +169 −9, …) and, on a
merge conflict, asks: **Keep both, then run the tests (Recommended)**, keep
either side, or leave it unmerged (then **Try Again** or **Discard**). Needs a
Cantrip host with `supportsChildTabs`; older hosts show children as ordinary
tabs and cards as text.

Tap the conversation or session controls to dismiss the keyboard, or drag the
conversation to dismiss it interactively. Chat stays at the latest message
while following a reply, but scrolling up lets you read earlier messages
without being pulled back down. Tap **Latest**, or scroll back to the end, to resume
following, also after older history has loaded.

Long prompts use compact plain-text previews in Home, every tab and the
queue. Tap **Read full prompt** to read bounded pages or **Copy all** for the
original text. This limits layout work, not the text sent to the agent.
Replies continue streaming normally; prompts remain one complete message.
For host-side responsiveness improvements, also update and reopen Cantrip on
the Mac (memory preparation and transcript encoding now run off the UI thread).

### Saved Macs

Pair Macs from **Settings › Macs › Pair a Mac**; you can save several. This device
works with one Mac at a time: the Mac in use is marked **Active**, each row shows when
this device last reached it, and the choice is restored when the app reopens. Tap a Mac
for its page: **Use This Mac** switches to it, **Re-enter Pairing Token** replaces its
token, **Advanced** shows how this device reaches it (to change that, remove the Mac and
pair it again), and **Remove Mac…** forgets the pairing and its token on this device.
The first Mac you pair becomes the active one; pairing another saves it without switching
(open it in **Macs** to switch). A failed pairing keeps the form and shows the error.

Sessions stay on the Mac that owns them. Switching clears the previous Mac's displayed
sessions and cached images before loading the new one, and neither switching nor removing
a Mac stops work or deletes anything on it; removing the Mac in use disconnects it.

Pairing tokens are saved in Keychain for this device only, so they never leave it in a
backup or device-to-device transfer. A new or restored iPhone keeps the saved Macs but
not their tokens, and those rows show **Pairing token missing**. Open the Mac's page, tap
**Re-enter Pairing Token**, enter the token and tap **Save and Connect**; the Mac keeps
its place, selection and history. Pairing the same address again, or opening a pairing
link for it, also restores the token on the saved entry instead of failing. Use **Re-enter
Pairing Token** after regenerating the token on the Mac or fixing a typo.

Without a saved URL, Cantrip Agent discovers Cantrip on the same local network with Bonjour and connects
directly using forward-secret TLS with the pairing token as a pre-shared key.
Save Cantrip's Tailscale Serve HTTPS URL to prefer Tailscale both at home and
away. The URL is stored in app preferences and the token is stored in Keychain.
Automatic routing tries Tailscale first and never probes or switches to LAN
while Tailscale works. If Tailscale fails, reads can fall back to LAN; independent
read-only probes restore Tailscale after two consecutive authenticated successes,
at least three seconds apart, without blocking LAN refreshes. Routine Tailscale reads
have a three-second total deadline; failed Tailscale routes back off for 15 seconds.
LAN connection attempts and reads have a two-second deadline; failed LAN routes
back off for 30 seconds. Discovery changes do not clear the backoff. When all
routes are cooling down, reads retry one route instead of locking out recovery.
Late failures cannot displace a newer successful route. Longer mutation and
image-upload deadlines are unchanged.

Before sending or changing a session, the app performs an authenticated read
to confirm reachability and any required host capabilities. This read can
fall back to LAN and try cooling-down routes if necessary, without waiting
for polling. The write is then sent once, on the exact route that passed
preparation; a background route change cannot move it to an unchecked host.

**Direct address** (optional) saves a Mac's encrypted listener as `host:port`,
for a Mac that can't run Tailscale but is reachable another way, such as a home
router advertising a Tailscale subnet route (e.g. `192.168.0.152:8766`). On that
Mac, set **Direct port** under Cantrip's Settings > Remote control; its status
line shows the address to enter. The connection uses the same TLS-PSK protocol
and pairing token as Bonjour discovery, so it stays end-to-end encrypted and the
plain HTTP API is never exposed. It is tried after the Tailscale URL and any
Bonjour match, with three-second connection and read deadlines, and **Tailscale
only** keeps it (that mode skips only Bonjour). A profile can have just a direct
address. The Home Screen widget and background Live Activity updates fetch only
through the Tailscale URL, so a direct-only profile doesn't feed them.

Enable **Tailscale only (skip the local network)** under **Advanced** when pairing a Mac to bypass
LAN discovery; this requires a saved Tailscale URL and Tailscale connectivity
when using a tailnet address. Automatic mode remains the default, and LAN-only
use still works without a saved URL. Sends and other mutations are never
automatically replayed after a connection failure: check the session before
sending again, since the host may already have accepted the request. If route
selection or the preparatory read fails, the error instead says the request
was not sent; retrying it cannot duplicate a write from that attempt.

A green dot beside the session picker means the app has recently
completed an authenticated request; gray means the connection is unconfigured,
unavailable, unauthenticated, paused in the background, or stale. Each successful
list/detail request renews connectivity; the ten-second stale window allows a
bounded failover plus the polling interval without flickering disconnected.
The dot indicates recent connectivity, not acknowledgement of a particular send.

### Long conversations and unreliable connections

With an updated Cantrip host, the app shows the **latest three complete
prompt-and-reply exchanges**, matching native Mac Remote. A new or running prompt
counts as the newest exchange. While the tab stays open, new exchanges add to
what it shows (up to 150 messages) instead of pushing the oldest out, so the
transcript never shrinks above someone reading it.
Scrolling up loads older history automatically, starting about a screen before
the top, all the way back to the start of the conversation. There is nothing to
tap: a small **Loading older messages…** row shows while a page downloads, short
pages keep loading while less than a screen of history sits above you, and your
reading position stays put as messages are inserted (including under the header).
Only one page downloads at a time, and nothing is requested once the start is
reached. VoiceOver users get the next page when focus reaches the top row. Every
loaded message includes complete text, reasoning, and all tool input/output by
default; there is no separate detail download on updated hosts. Opening a tab or
polling never prefetches older pages. A failed page pauses automatic loading and
shows **Retry** in that row; a history reset or cache clear also clears it.
Older pages target 30 messages and 192 KiB, but always include at least one whole message
and extend back to its user prompt when available. Large answers or
multi-response turns can exceed the soft count/size limits so the prompt stays
visible before its output. The initial three exchanges and send acknowledgements
keep all their continuation/council responses even beyond those limits.
The host retains its live history, and
submitted/queued prompts are not truncated. The full-details button remains
available for older hosts that still send previews.

The tab list publishes independently of conversation downloads. If a detail
read times out, cached messages remain visible with a separate retry notice;
a successful tab-list read still counts as a working connection. Failed
connection reads show **Reconnecting...**. Cached conversations are scoped to
the selected server and cleared when its configuration changes.

Unchanged session revisions skip conversation downloads entirely. Foreground
polling waits 1.5 seconds while any tab is working/queued or recovering, and
5 seconds while idle; a poll that finds nothing new changes nothing on screen, and a
message redraws only when its own content changes. A tab opened fresh starts
from the latest three exchanges, with up to five tabs cached. Older history loaded by scrolling
stays expanded through polling and cached-tab selection. On iPhone and Duo,
cached row heights guide the initial scroll position. Visible rows fit their
current contents when a tab reopens and as Markdown or streaming text changes,
so messages and status cards stay separate.
Ungrouped legacy pages retain the 120-message cache limit; unpaged legacy
snapshots remain intact so their older messages do not become inaccessible. Lightweight
reads retain 3-second HTTPS / 2-second LAN deadlines.
Conversation pages and full-message downloads allow up to 20 seconds without
blocking the polling/mutation gate; tab polling continues during slow recent-page
loads. LAN connection establishment still has a 2-second deadline, and uncertain
mutations are never replayed.

These changes need both the updated phone app and an updated, reopened Mac
host, including three-exchange mutation acknowledgements. Older hosts remain
readable but may still return smaller recent pages or full snapshots. Older
history paging covers messages currently available in the live session.

**Auto** is the default for Cantrip typed and voice messages. A bounded,
tool-free inference on the Mac distinguishes useful context, changes of
direction, and follow-up tasks. Clear changes can redirect; context injects
when supported; uncertainty, unsupported routing backends, and inference
failures stay queued. The host reports the delivery decision below the session
controls. The small delivery menu retains one-message Queue/Redirect/Inject
overrides, then resets to Auto.

Update and reopen the Mac host before using Auto. Cantrip Agent checks
`supportsAutoDelivery` before sending; older hosts show an update notice
without sending or discarding the draft. Manual modes remain compatible.
The router uses Copilot Mini, Claude Haiku, or the configured local model;
the local lane never falls back to a cloud provider.

In a Cantrip session, tap the circled **+** on the left inside the composer
(**Attach images or video** in VoiceOver) to choose photos/screenshots from
Photos, select image files, or paste a copied image. You can also paste straight into the
message box: touch and hold it and choose **Paste** (or press ⌘V on a keyboard) with a copied
photo, screenshot, video or file, and it's attached. Copied text still pastes as text. Tap a draft thumbnail to
view the full image, or use **x** to remove it before sending. Up to four images can be sent
at once; each is oriented, resized to at most 2048 pixels per side, and
JPEG-compressed to at most 1 MB without the original photo's location metadata.
Image drafts are scoped to their session and are kept in memory if sending
fails. They are not automatically retried: after a lost connection, check the
session before resending to avoid duplicates.

Attachments require the updated **macOS Cantrip host** with a Claude, Copilot,
or Codex backend; older hosts and unsupported backends are blocked explicitly.
The Mac stores the uploaded files under
`~/.cache/Cantrip/remote-attachments/` so queued and recovered runs can open
them, using the same image-file tools as local Cantrip attachments. This does
not capture or consume any context staged by the person at the Mac. Image
attachments don't apply to the text-only Private Local tab or to shell/slash
commands.

Sent and queued images appear as **tappable thumbnails instead of Mac file
paths**. Tap to open a full-screen, aspect-fit viewer; pinch or double-tap to
zoom, drag to pan, and tap **Done** to return. Previously uploaded images also
work when their files remain on the Mac and their session is open.
This requires the updated Cantrip host as well as Cantrip Agent; older hosts
retain their text-only attachment display. Downloads use the existing paired
Tailscale/LAN connection, with an in-memory cache cleared when pairing changes.
Missing files or connection failures show a retry state, not a blank image.

### Generated previews in replies

With **both Cantrip Agent and the Mac Cantrip host updated**, assistant-generated
PNG/JPEG screenshots appear inline where they are referenced in the reply.
Tap to open the full-screen viewer and pinch or double-tap to zoom. Failed
loads show a retry action. No public image hosting or temporary Safari gallery
is required; images use the existing paired Tailscale/LAN connection.

The agent should save output directly under `~/.cache/Cantrip/` or in its own
Copilot session files folder (subfolders are fine) and include a standalone
Markdown image, for example
`![Landscape preview](~/.cache/Cantrip/landscape-preview.png)`. Absolute paths
and local `file:` URLs are supported too. Tapping a Markdown link to the same
kind of image opens the full-screen viewer. Up to eight previews per message
are supported; arbitrary paths, other tabs' folders, upload directories and
code examples do not grant file access. Private Local retains its plain-text
output behavior.

Inline previews are at most 960 pixels; full-screen images retain up to 4096
pixels per side, with a 4 MiB delivery limit and source metadata removed.
After the first successful load, the Mac keeps a session-scoped copy so the
preview survives source-file cleanup and host restarts. Cached previews still
require a current reference in that session's assistant history. Older replies
can display previews if their source images remain available. Update and reopen
the host to activate delivery; a Cantrip Agent-only update cannot read Mac files.

Questions that wait for your answer ("Copilot needs your answer") show their
images too, in the reply panel above the composer and in Cantrip Home's
Background list. The question reads like a reply, and its images sit in one
row of thumbnails above the answers. A bold label right above an image becomes
its caption. Tap a thumbnail for the full-screen viewer. An image placed right
under a line of text, with no blank line between, also shows in replies.
Approvals keep their exact text.

### Interactive views in replies

With **both Cantrip Agent and the Mac Cantrip host updated**, interactive MCP
App views that Copilot tools return, such as Mobbin screen galleries, appear
above the reply. Swipe sideways through a gallery and tap a screen to open it
in Safari. Each view runs isolated in its own web view and can load only the
domains its server declared. If a view asks to send a message, Cantrip Agent
shows the exact text for approval first. Views are hidden when **Show
interactive MCP App views** is off on the Mac.

### Link preview and inline map cards in replies

When an assistant reply links to a public web page (such as an Apple Store
product page), the Mac fetches and caches its Open Graph metadata without
cookies and attaches up to three `linkPreviews` cards (`title`, `siteName`,
`domain`, optional cached `imageID` via `/api/v1/link-previews/image`, and the
site's icon `iconID`, shown beside the domain). Tapping
a card opens the URL in Safari or the default browser. Private, loopback, LAN,
`*.ts.net`, and signed/token URLs stay plain links and are never unfurled.

When an assistant reply includes a `cantrip-places` block (or recommends real
places resolved by the Mac with Apple MapKit and OpenStreetMap Nominatim), the
message carries a `placeCard` with numbered pins, ratings, categories,
open/closed status when known, and tap-through actions for **Directions**,
**Call**, and **Website**. Native iOS and macOS clients render an interactive
MapKit map with numbered markers — floating a scrollable place list over the
map when the card is at least 600 pt wide, and stacking the list below the map
on narrower cards (iPhone, iPhone Duo folded or unfolded beside the sidebar).
The camera is fitted so every pin and its label sit in the area the list
doesn't cover. The Mac leaves out link cards for links the map already covers
(a place's website, or a link named for a place).

When a reply asks about the weather, it ends with a `weather` block naming the
place, and the message carries a `weatherCard` the Mac built from Open-Meteo
(never numbers the model wrote): the place and whose location it is ("Your
iPhone's location", "The Mac's location"), now, today's high and low, the next
12 hours and 10 days, the update time and Open-Meteo's attribution. If the Mac
can't get a forecast the card says **Forecast unavailable** and why. The card
uses the map card's container (680 pt wide at most, dark), every hour and day has
a VoiceOver label, and a malformed card never stops the message from showing.
Link cards for weather sites are left out under it.

When an agent runs a build, test run or upload in a tab (xcodebuild, `swift build`, make,
Gradle, npm/Expo/EAS builds, fastlane, App Store uploads…), the reply shows a build card
(docs/cards.md "Build cards"): the command and its folder, then a bar with the elapsed time,
which the app counts itself once a second from the Mac's start time (only that card redraws).
When the Mac has timed the same command before it shows the usual time and the time left; when
the tool prints `[n/m]` steps the bar follows them; with neither, a segment sweeps across the
bar from left to right, timed from the clock so polls never restart it (a still bar under Reduce
Motion). When the build ends the card shows Succeeded, Failed (with its exit code) or Stopped and
the total time. Footer lines that don't fit side by side stack (iPhone, Duo folded). A reply
that runs several builds keeps one card that changes in place: the newest running build leads,
builds running beside it keep their own bar, and finished ones become rows under **Earlier
steps** with their result and time (the latest five). That list starts collapsed to one line
with a summary such as "2 steps · 1 failed" (red for a failure, amber for a stop, green when all
succeeded); tapping it shows the rows, and it stays open while the card updates.
Data transfers (rsync, downloads, device copies and installs, `push-…` scripts) get the same
card (docs/cards.md "Transfer cards"): the bar follows the bytes the Mac read from the command,
the line under it says how much is done and how fast (`27.0 GB of 29.1 GB · 34.5 MB/s`), and the
time left counts down from the Mac's estimate at that rate. The app draws it from the same
blocks, with an up, down or two-way arrow in the header.

### Live agent browser preview & interactive frontend inspector

When the Mac has an agent-only Chrome driven by `agent_chrome` (or legacy
`browser`), replies that use it show a **Live** card following the page (up to
about ten pictures a second). Once a turn ends, tap **Inspect Page** (under the
latest browser reply, in the tab menu, or in the macOS Home Window toolbar on
web/localhost tabs) to reopen any non-private Agent Chrome tab on demand. Inside
the full-screen viewer, toggle **Pick Element** and tap any DOM element to draw
its bounding-box highlight and inspect its unique CSS selector,
`data-testid`/component hints, computed styles, scrubbed outer HTML, and cropped
element image; open **Errors** to view the scrubbed in-memory console & 4xx/5xx
network error buffer; and tap **Attach to Prompt** to place a structured context
chip (plus the element crop) above the composer. Strictly read-only: never
clicks, types, navigates, or captures private/password-manager pages.
Needs an updated Mac Cantrip host (`GET /api/v1/browser/frame`,
`POST /api/v1/browser/pick`, `GET /api/v1/browser/diagnostics`).

### Subagent monitors in replies

With **both Cantrip Agent and the Mac Cantrip host updated**, replies that spawn
Copilot subagents show live monitor cards. Foreground cards stay pinned above
the composer, so they don't scroll away as the reply grows. Active background
tasks use a compact **Background task** button above the composer; tap it to open
a sheet with every running watcher and its details. Cantrip Home moves this into
its top-left **Background** button instead. When a subagent finishes,
its card moves into its reply at the point it ended, after the paragraph that
was being written. Each card shows the subagent name, status, its latest
reasoning step, elapsed time and token count. On a folded iPhone Duo, whose outer
screen is short, a pinned card is one row (the name, then the current step and
elapsed time, with **Stop**) until you tap it, the **Queued messages** card is one
line with **Send now**, and the status line above the composer keeps to one line.
Expand a card for its reasoning steps, the latest subagent message or an error,
and tap **Stop** on a running or waiting card to stop just that subagent.

### Cantrip Home

**Cantrip Home** is the default lane, backed by one permanent, hidden session on the
paired Mac, with every project tab in its drawer (above). Turn it on in the Mac Cantrip
settings. It keeps the model selection, tools, attachments, voice, input requests and
streaming chat of tabs, and uses bottom **Chat**, **Tasks**, **Artifacts** and
**Builds** destinations. These use Apple's native Liquid Glass tab bar, which moves into
the system vertical edge automatically on iPhone Duo.

Home's chat header features **Pip**, a mascot: a fluffy purple hooded plush with
a star pin, shown large and centered above the conversation with a bold name
pill, Muse-style, while glass **Background** and menu buttons float in the top
corners. Pip also greets you in an empty chat and names the
composer ("Message Pip…"). Messages rest below it and scroll softly
underneath. Tap the mascot or pill to switch backends. Its expression follows
the session and changes as a run moves between steps: blinking at rest,
thinking with sparkles while reasoning, scanning with a magnifying glass while
reading or searching, spinning gears with focused brows while running commands
or editing, a typing bubble while the reply streams, leaning in while you
dictate, chatting while a reply is read aloud, curious when Cantrip needs your
answer, worried with a sweat drop after an error, and dozing while
disconnected; it hops happily when a reply finishes. VoiceOver reads the same
status, except work, which is announced only by the status row above the
composer; Reduce Motion or Low Power Mode holds a still pose. While a run
streams, its status shows only above the composer, so the header stays
translucent. Choose **Customize Mascot** from Home's menu to switch
looks: the default **Starry Plush**, a green **Dino Hoodie** with felt
spikes, hood eyes and soft teeth, or **Panda Kitty**, a blue-grey British
Shorthair cat with a round cartoon face, big copper eyes and whiskers in a
panda onesie with round black ears, pink toe-bean paws and a bamboo-leaf clip,
whose tail sways with its mood and puffs up when something goes wrong. A live preview cycles through each mood, and
you can rename Pip there too (up to 20 characters; blank restores Pip). Choices
are saved on the device. Backend menus and Settings still call the lane Cantrip
Home.

On a cold launch (not when resuming from the background), the launch screen
shows Pip in the Dino Hoodie on black, in light and dark mode alike, since the
app is dark-only. The splash then picks up from that exact frame: Pip hops
hello and the **Cantrip** wordmark fades in, and about a second later
everything fades into the app. The app restores and reconnects underneath the
whole time. The splash leaves as soon as the visible chat is ready (1–1.5 s
total), never waits on a slow reconnection, and skips straight to the target
for notification and link launches. Tap it to skip. With Reduce Motion or Low
Power Mode, Pip stays still and the splash only crossfades. VoiceOver ignores
it. `LaunchPip` in the asset catalog is rendered from `CantripLaunchPipBadge`.
After changing Pip's renderer, regenerate it with
`TEST_RUNNER_CANTRIP_LAUNCH_ART_DIR=<dir> xcodebuild test ...
-only-testing:HermesTests/CantripLaunchSplashTests/testRenderLaunchArt`, then
copy the PNGs into `LaunchPip.imageset`. A pixel test fails if the asset and
the splash's first frame drift apart.

When replies from different threads interleave (a background agent finishing
after you've moved on, or a handoff's result card), Home draws them like inline
replies in Messages: a reply from another thread quotes the prompt that started
it in a small blue bubble, joined to the reply by a curved line in the left
margin. The bubble sits below the previous answer's Activity and Reply controls,
including when you scroll back to a completed handoff. Replies right after it
in the same thread don't quote it again: the line
runs on past them and curves into the last one. That prompt says **N Replies ›**
under it. Tap either to open the
whole thread over the blurred chat (the prompt and every message in it, whole);
**✕** closes it. The thread comes from the Mac, so it opens even when the
prompt is in older history that hasn't loaded, and it refreshes while open.
The Mac's Home window shows the same over its window.

Background work stays out of Home's chat. The top-left **Background** button
shows a count and pulses while anything runs; tap it for one sheet with the
chat's own watchers (with **Stop**), queued runs, and recent scheduled-task and
incident runs from the Mac's hidden background conversation with their status,
timing and full result. **Full Log** opens that conversation. Scheduled and
incident runs need Cantrip host v1.0-121 or later.

When a background run needs you, the **Background** button shows a **?** badge,
and the sheet lists the run under **Needs your input** with its approval or
question right there: **Approve once**, **Deny**, a choice, or a typed answer.
The answer goes to that run's hidden session, which continues; nothing opens as a
Remote tab. A Tasks row whose run is waiting shows **Needs your input** with
**Respond**, which opens the same request. The push for a background run's
request (**Cantrip Home needs your input**) opens Home's Background list on that
run. Answering in place needs Cantrip host v1.0-131 or later; on older hosts,
**Open** shows the live run, which now stays open while it polls.

Home reads each message for intent. Questions, status checks and other
references to a project are answered right in Home. When you ask for changes to
a project that has an open Cantrip tab, Home hands the work to that tab
and shows a nested task card under its reply: live status while the tab works,
the tab's result when it finishes, and **Open tab** to jump straight to it.
A question one tab asks another (`cantrip tab ask`) gets the same card labeled
**Asked tab**, headed by the question's first sentence, then **Answer from tab**
with the reply.

Create automations or structured trackers conversationally in Chat. Automations
can use one-time, interval, weekday, or monthly schedules (a day of the month or
its last day). A tracker carries a validated
field and presentation schema, so Tasks renders native searchable list, detail,
add and edit screens without task-specific app code; records can also be updated
through Chat. Long-text values use full-width, left-aligned blocks so generated
bullets and multi-line summaries remain readable. Tasks still supports review,
editing, pause, resume, deletion and
recent run outcomes. Touch and hold any task, then drag it to reorder the list;
VoiceOver offers **Move up** and **Move down** actions. The drop shows
immediately, is saved on the Mac, and syncs to other devices; a failed save
restores the previous order. Reordering needs an updated Mac host
(`supportsReordering`). Scheduled results appear in the Home conversation.

**Views** are screens Cantrip Home builds when you ask for one ("make me a homelab status
board", "a view of this week across my trackers"; see `docs/views.md`). They list under **Views**
at the top of Tasks, pinned first, with a lock on views that read a private server. A view opens
on its own screen: its card at the full readable width, drawn with the card blocks plus sections,
tabs (a segmented control), tables (rows scroll sideways when they don't fit), line and pie
charts and the view's buttons. The screen fetches the view again every `refreshAfter` seconds
while it's showing; pull down or **Refresh** has the Mac read its tools again, and **Pin**/**Unpin**
and **Delete** (after a confirmation) change it on the Mac. Every button asks first (its
`confirmTitle` and `confirmMessage`, then its own label or Cancel) and only then posts
`{"confirmed": true}`; links open only public web pages, a record opens its detail, a started run
shows its message for a moment and an **Ask Home** button switches to Chat. Chat cards never draw
a view's buttons. Views need a Mac whose tasks snapshot says `supportsViews`. DEBUG builds draw a
saved `GET /api/v1/home/views/<id>` answer with `-CantripUITestViewFixture /path/view.json`, and
`HermesUITests/CantripViewsUITests` drives the screens against a Home host that serves views.
**Upcoming** sits between Views and Tasks and lists everything the Mac will run later: Home tasks'
next runs, steps a tab or Home scheduled, waits, background jobs and the Mac's recurring jobs. The
header counts them ("Upcoming · 12") and folds like the others (remembered on the device). Items
come in the Mac's order under **Next up** (the first six, then **Show all**), **Waiting**,
**Repeating** and **Paused**. Each row shows what it will do, then when ("Today 10:35 PM",
"Tomorrow 3:00 AM", a weekday within the week, else the date, in the device's time zone; or its
schedule, such as "Every 15 minutes"), its schedule and who set it up, plus a detail line when there
is one. **Cancel**, **Stop** or **Pause** asks first with the Mac's question (**Keep** leaves it);
**Resume** acts at once. What the Mac did shows for a moment above the tab bar and VoiceOver
announces it. VoiceOver reads each row as one element with Cancel or Resume as its actions, and at
the accessibility text sizes the button moves under the text. The list is read only while a Tasks
screen shows. `HermesUITests/CantripHomeUpcomingUITests` runs it against a Home host that lists
Upcoming.
Documents and media created as Home deliverables are collected automatically in
Artifacts. Images and videos show thumbnails (videos with a play badge and
duration); documents and audio keep type icons. Thumbnails load lazily, at most
three at a time, and are cached in memory and on disk until the file changes;
unpairing deletes them. An updated Mac host is needed for thumbnails; older hosts
show the type icons. Images open in the full-screen viewer, and everything else
opens in the system preview. The menu on each artifact (or touch and hold) saves
the original file: **Save to Files…** and **Share…** (AirDrop, Mail, other apps)
on iPhone and the Duo, **Save As…** in a Save panel opened in Downloads on
the Mac's Home window. Artifacts in a folder, such as a knowledge graph with its data and
playbook, also save or share the whole folder as one zip. Files come straight
from the paired Mac over Tailscale or the encrypted local network and are written
to disk as they arrive; nothing gets a public link, and the temporary copy is
removed once the share sheet or Files closes. The same menu can permanently
delete the file from the paired Mac.

**Builds** lists every app build on the Mac's private over-the-air install page
(`~/Sites/ota`, published with `ota-publish.py`), read through the paired host's
`GET /api/v1/home/builds` route. One card per page entry shows the app icon, title,
version (build), publish time, size and profile type, with a prominent **Install**;
**N older builds** opens a sheet listing them, each with Install, and pull to
refresh reloads the list. Every card is as tall as the tallest, with its actions at
the bottom (at accessibility text sizes each keeps its own height). An unfolded
iPhone Duo shows two apps per row (one at accessibility text sizes); other iPhones
show one and iPad as many as fit. Install first checks that the page answers (it is tailnet-only), then hands
the build's `itms-services` link to iOS, which shows its install prompt; if Tailscale
is off, the build is gone, or iOS can't open the link, an alert says what to do.
Installing Cantrip Agent itself asks first, and entries sharing a bundle ID say that
one replaces the other. The tab is read-only and
iPhone-only (the Mac has no installer); icons are cached by build in Caches.

The full-screen image viewer (Artifacts and chat images) works like Photos: at
minimum zoom, drag the image up or down and it shrinks while the screen behind
shows through; let go past a short distance or flick to close it back into its
thumbnail, or let go early to spring back. While zoomed in, drags pan instead.
**Done** and VoiceOver's two-finger scrub (or the **Close image** action) also
close it, and Reduce Motion replaces the zoom and shrink with fades. Real-touch
checks live in the `HermesUITests` scheme, which launches a DEBUG-only fixture
(`-CantripUITestImageViewer`). Scheduled work runs only while
Cantrip is running on the Mac.

### Reasoning steps in replies

Cantrip replies show a **Reasoning** section with one titled step for each
reasoning block, usually one per model call, instead of tool calls such as
shell commands. While a reply runs, the collapsed section shows the latest step.
Tap a step to read the rest of it. Tool calls are still shown on the Mac and in
the browser Remote. A Mac host without this update shows all of a reply's
reasoning as one step.

### Prompt context

A small line under each prompt you send shows how many tokens were in the
model's context and how full its window is, for example **38.2k tokens of
context · 19% of 200k**. Tap it for the breakdown: system instructions, tool
definitions, the conversation so far, this message's estimated size and how much
of it Cantrip added (memory and context), then the run's model calls, input
tokens with the cached share, output tokens and the latest context size. Copilot
tabs report the full breakdown; Claude Code reports totals. A Mac host without
this update shows no line.

### Video analysis

Use the composer's **+ > Video Library** or **Choose Video File** to attach
one MOV/MP4 clip, up to **100 MB and five minutes**, instead of images. Tap its
preview to play it locally, or remove it before sending. Add a question if
desired; a video-only message asks the agent to analyze the clip.

The original video is uploaded to your paired Mac, including its **audio and
metadata**. Cantrip verifies its SHA256 and decodes four oriented, timestamped
preview frames for an initial visual overview. These are sparse samples, not
continuous video understanding. The agent also receives the original file path
so it can inspect motion, additional frames, or audio with its available tools.
**Audio is not automatically transcribed or analyzed.** Sent/queued messages
show the video description, sample times, and tappable frame thumbnails.

Preparation/upload progress and cancellation appear above the composer.
Transfers use confirmed, idempotent 1 MiB chunks; retrying a retained draft
resumes from the Mac's confirmed offset. Tab polling continues during upload.
No agent prompt is submitted until uploading and preview preparation succeed.
The final message is still a one-shot mutation: if its acknowledgement is lost,
check the session before resending. Pausing or backgrounding the app cancels a
pending video upload, keeping the draft for retry while the app remains alive.

Originals live in `~/.cache/Cantrip/remote-videos/` on the Mac; preview images
use the existing image attachment store. Sent videos remain available to
queued/recovered work. Unsubmitted uploads reserve at most 500 MB total;
uploads older than 24 hours are reclaimed when starting another upload.
Drafts are temporary and scoped to the selected server/session; this is not a
background upload service or a persistent offline outbox.

Both apps must be updated, and the Mac host reopened. A Claude, Copilot, or
Codex backend is required (`supportsVideoAttachments`). Legacy hosts are
blocked before uploading; videos cannot accompany shell/slash commands or
image attachments. The browser/Mac Remote composer remains text-only.

### Usage limits (Claude Code and Copilot)

The **usage gauge** sits in the row beneath the chat title. It shows **AI credits used / total**
in compact form (for example, `35.5K / 1M`). Used credits are total minus remaining;
additional usage is reported separately. Tap it for the full credit amounts, a secondary percentage
progress bar, the reset date/time, additional-usage status, account, and
last-checked time. It works from Home and every tab (except Private Local) without
switching sessions.

The sheet (**Usage Limits**) also shows Claude Code's 5-hour session and weekly
limits with reset times, and on a Mac running Claude Code the header gauge
leads with the Claude window closest to its limit (for example `Week 32%`).

This reads the accounts signed in on your **Cantrip Mac** (Claude Code and the
`gh`/Copilot sign-in), not a phone login or a per-chat token estimate. Existing
Remote pairing is used for the read-only `/api/v1/copilot/usage` endpoint;
credentials never reach the phone. Claude's limits need Cantrip 1.1.4 or later;
an older host shows only the Copilot allowance, and a much older one an explicit
update notice.

The Mac refreshes at most once per minute, shared with its Usage panel. Mobile
polling stops in the background. Pull-to-refresh reads the host cache without
bypassing its throttle. Failed or old readings say **Stale**; unavailable data
shows **--**, not zero or a full allowance. Re-pairing clears the old account.
Credit amounts use the account's reported units directly, with up to two decimal
places in details. Positive amounts below `0.01` display as `<0.01`, not zero.
Missing amounts are explicitly unavailable; they are not estimated from rounded
percentages. Legacy request plans retain request labels, and unlimited plans
show **Unlimited**. Reset dates use your local time, and remaining budget does
not rule out short-term/model throttling.

### Cantrip memory

Open **hamburger menu > Cantrip Memory** to browse the connected Mac's saved
environment/conventions (`MEMORY.md`), preferences (`USER.md`), procedure notes,
and daily session history. The list shows filenames, sizes, and last-updated
times; search filters filenames across the vault, not just the loaded page.
Core files also show their character usage and configured cap when opened.

This is read-only: it does not edit files, create a memory folder, record
retrieval usage, or send a prompt to an agent. Saved files remain readable when
memory is disabled on the Mac. Only regular Markdown files in the configured
memory folder and its `sessions` directory are exposed; hidden files, symlinks,
hard links, and other directories are excluded.

The list loads 50 files at a time; **Load more files** fetches the next page.
Opening a file requests one UTF-8-safe 16 KiB page; **Previous** and **Next**
read the rest without downloading the entire folder. Each page ends at a line
break (the next page starts there), so it renders on its own.

Files show as formatted Markdown (headings, lists, tables, code, links) by
default; **Markdown source** shows the exact saved text instead, and the choice
is remembered. A code block that continues onto the next page stays a code
block there. Both views allow selection and load nothing from outside the Mac:
images show a placeholder, and only web and mail links open, in the browser.
If a file changes between pages, **Reload file** starts with its current
contents rather than joining different versions. Refresh/retry failures are
visible, and changing the paired server clears the viewer's state.

Requires updated Cantrip Agent and an updated, reopened Cantrip host. Older
hosts show an update notice. Uses existing paired LAN/Tailscale access; memory
reads have a 20-second content deadline and do not block chat polling or sends.

### Skills & Rules

Open **hamburger menu > Skills & Rules** under **Cantrip Mac** (or the same action in
a tab's menu) to see the one skills library Cantrip on the Mac gives every backend.
Skills are Mac-wide, not per tab, and are edited on the Mac (`cantrip skills edit NAME`).

- Each skill has an on/off switch (for every backend), its description, which backends see
  it ("Seen by: …" or "No backend sees it") and any problems as warning lines.
- **Relink** links everything again and briefly lists what changed.
- **Folder rules** lists each folder's rules file and its line count, with the file it's
  mirrored to.
- **Drift** lists rules files that have drifted; **Check now** runs the check on the Mac
  ("Checking…" while it runs, then "Last checked …" or "No drift found").

The sheet reads every 10 seconds while open, and every 2 seconds while a drift check runs.
A refused change shows the Mac's reason; nothing retries on its own. Macs whose Cantrip
doesn't share skills yet show an update notice instead. The Mac's Home window and Windows
offer the same screen.

### Saved Private Local tab in Cantrip Remote

The updated Mac provides a permanent **Private Local** tab. It keeps conversation
history and run recovery on the Mac while routing inference **only to your
self-hosted Ollama or OpenAI-compatible server** (oMLX, LM Studio, mlx-serve). "Local" is the self-hosted label, not a requirement
that inference runs on the Cantrip Mac. The server can be on another computer
or NAS. It never falls back to Copilot or other cloud models.

Open this tab's **Chat menu > Private Local Settings**, or its tab actions, to
choose the **Server API** (Ollama or OpenAI-compatible; shown when the Mac supports
the choice) and set your self-hosted server's HTTPS base URL (ending in its API
version path, such as `/v1`, for OpenAI-compatible servers), installed model,
context tokens and system prompt. OpenAI-compatible servers set their own context
size. **Load server models** reads that server's installed models through
Cantrip. Install models on the chosen server, which must be reachable from the
Cantrip Mac. LAN/Tailscale HTTPS URLs and reverse-proxy base paths are supported.
HTTP is allowed only on loopback; `http://127.0.0.1:11434` still means the Mac,
not the phone. Save while idle; stale/busy writes are rejected and uncertain
writes are never replayed. The same configuration is available in Cantrip.

This tab cannot be closed, cleared, unlocked or changed into a cloud tab.
Shell/slash execution, Council, shared-memory logging, push summaries and
automatic external content are disabled; read-only tools are optional. Replies
render Markdown like other tabs, but images are never loaded (each shows its
description). Auto queues locally,
and drafts stay with their tabs. Model input context remains bounded even though
the full saved conversation is retained. The configured server must be
yours and trusted, not a managed-cloud inference gateway. Cloud aliases,
unencrypted non-loopback URLs and automatic redirects are refused; TLS
certificate validation stays enabled.

Remote access remains **Cantrip Agent -> Cantrip Mac -> self-hosted model server**.
This is saved self-hosted chat, **not incognito or additional encryption at rest**.
The Mac account, backups and paired devices can access its history. It is separate
from Cantrip's older unsaved Private mode. Selected conversation context is sent
to your configured server for inference, so that server's logging/storage policy
also applies. Updated native builds and a host reopen are required.

### Per-tab model settings

Open **Chat menu > Model Settings**, or use **Model Settings** in a tab's
actions, to change its backend, model, reasoning effort and context window. **Backend** (on
Macs that let a tab run on its own backend; not for Cantrip Home) is a menu: **Mac's backend**
first, then Copilot, Claude Code, Codex and Antigravity. A backend not installed on the Mac is
greyed out, and one that may not run now says why ("Signed out on the Mac"). Picking one saves
at once: the next message runs there and continues the conversation with its recent history,
the model list below switches to that backend's (with the model the tab last picked there),
and at a usage limit the tab moves to the Mac's backend first. **Model** opens a
picker: **Auto (Mac default)** first (it follows the Mac), then the tiers **Fast**,
**Standard** and **Deep** with what each is for and the model it runs now, then the Mac's
models grouped by the tier that lists them, each with its context window and Copilot's
price. **Effort** is a segmented control (a menu when it doesn't fit), and the context window
is under **Advanced**. The model list is read again from the Mac each time the sheet opens.

Each change saves on the Mac at once, for this tab only, while the tab, queue and shell
are idle; the Mac rejects busy changes and the sheet shows why. Uncertain writes are never
replayed. Switching servers closes the sheet. The usage-limit backups, which are for every
tab, are in **Settings › Models**.

The next prompt uses the saved options without clearing the visible transcript.
Copilot rebuilds its runtime with recent conversation history, rather than
transferring the previous model's full internal context. Standard/Long labels
show input budgets; the advertised maximum is shown separately. Long context
may cost more. **Refresh models** reads account metadata without sending a
prompt; errors retain the cached catalog.

### Slash commands and skills

Type `/` at the start of a tab's or Home's composer to list the commands, custom commands and
skills of that tab's backend on the Mac (Copilot, Claude Code or Codex), filtered as you type.
Each row shows the command, its argument hint, a description and where it comes from.
Tapping a command that takes no argument sends it right away; anything else is inserted so
you can type the argument. **/model** opens the tab's **Model Settings** where the tab has
them. Commands Cantrip can't run from a phone stay listed but dimmed, with the reason. The
list closes once you type a space, never shows for paths such as `/Users/...`, and holds
at most 50 rows in a scrollable area above the composer, about two and a half rows tall.
On iPhone Duo unfolded with the sidebar open there is no pop-up: the sidebar's **Skills** section
(grouped as *Your skills & commands*, *Built-in* and a collapsed *Can't run here*) filters as
you type, highlights the best match and opens itself if collapsed; with a hardware keyboard
Up/Down, Tab, Return and Escape drive the highlight as on the Mac's Home window. Tapping a skill there
follows the same rules.

The list comes from `GET /api/v1/sessions/{id}/commands`, cached per tab for 30 seconds and
refetched when the tab's folder or model settings change. Older Macs without
`supportsBackendCommands` show no list, and a failed request never blocks sending: the text
is sent exactly as typed. Logic and matching rules live in
[`Sources/BackendSlashCommands.swift`](Sources/BackendSlashCommands.swift). Debug builds
launched with `-CantripUITestBackendCommands` serve a generic fixture list, and
`-CantripUITestComposerText /pl` types into the composer for screenshots
(`-CantripUITestSlashScrollToEnd`, `-CantripUITestHardwareKeyboard` and
`-CantripUITestChooseSlashCommand usage` scroll, highlight and choose a row).

### Mention a tab with @

Type `@` at the start of a word in Home's or a tab's composer to list the open tabs you can
point the message at (child tabs too, never private or Private Local tabs, Home itself or the
tab you're writing in), in the tab list's order and filtered as you type (case and accents
ignored; title, then word starts, then anywhere in the title, then the project folder; at
most 8 rows). Each row shows the tab's status glyph, its title and what tells it apart:
*Child of …*, the project folder, *Working* or *Needs your answer*. Picking one inserts
`@Title ` and a chip above the composer; the chip's ✕ removes the mention and its text, and
deleting the text drops the chip. Two picked tabs with the same title get distinct labels
(`@Sony TV (tv-two)`, else `@Sony TV 2`). An `@` inside a word (`a@b.com`) never opens the
list, and a space with no match closes it. With a hardware keyboard, Up/Down move the
highlight, Return or Tab picks (Return doesn't send while a row is highlighted) and Escape
hides the list for that `@`. The list shows above the composer in every layout, iPhone Duo's
sidebar layout included.

Sending turns each picked mention into `@[Title](cantrip-tab:<UUID>)` inside the normal
message text (same endpoint), so Cantrip on the Mac acts on exactly that tab. Transcripts,
queue rows and thread quotes show it as a bold **@Title** (a link that opens the tab while
it's open); copies and previews read `@Title`. Text typed by hand without picking stays
plain. Needs a Mac whose sessions report `supportsTabMentions` (and `mentionable` on the
tabs); older Macs show no list. Logic in
[`Sources/CantripTabMentions.swift`](Sources/CantripTabMentions.swift), views in
[`Sources/CantripTabMentionViews.swift`](Sources/CantripTabMentionViews.swift).

### Start fresh in a tab

**Start Fresh** (after **Model Settings** in the Chat menu and a tab's actions) keeps the
tab's name, folder, model settings, lock and every visible message, but its next prompt
starts a brand-new model session: nothing above the divider Cantrip adds (**Started fresh —
earlier messages aren't sent to the model**) is sent to the model. Use it when a tab keeps
failing because of an earlier turn. When the latest error repeats the previous one, that
error also shows **Start Fresh** and **Change Model** (**Private Local Settings** for the
Private Local tab) buttons.

Start Fresh is unavailable while the tab is working or has queued messages, and in Cantrip
Home. It requires the host's `supportsStartFresh` capability; older Macs show an update
notice. The Mac's reason is shown if it refuses, and nothing is deleted.

### Continue a failed task

When a task fails or times out on the Mac, including after a dropped network, it doesn't retry
by itself. It stops on its error message, which shows **Continue**, and messages queued behind it
wait. Tap **Continue** to pick the task up from where it stopped; the queue runs after it. To go
ahead without it, use **Send now** on a queued message: the failed message keeps **Continue**, so
you can come back to it later, and it continues as a new run with the original request.

Continue checks with the Mac first, so a row that no longer offers it (the task already continued,
or the tab is working) is refused with the Mac's reason, and nothing is sent. Macs without
`supportsContinueFromMessage` keep the tab's **Resume** instead; the tab's Resume is hidden while
an error row offers Continue.

### Delete a message

Long-press a prompt or an error in a tab or Cantrip Home's chat (right-click on the Mac's Home window) and
choose **Delete Message**, then **Delete** to confirm. Cantrip on the Mac removes the message and
the rest of its exchange (the prompt and its reply) from the tab's history, so the model doesn't
have them anymore; this can't be undone. To delete a reply, delete its prompt. The same menu has
**Copy**. Replies have no menu, so their text keeps the system's selection (partial copy, Look Up,
Translate). Delete Message shows only while the tab isn't working, on Macs with
`supportsDeleteMessage`, and never on Start Fresh dividers, handoff results or child tab cards.
Messages deleted on another device disappear here too, from loaded older messages and open
threads as well. If the Mac refuses (the tab started working, or the message is already gone),
its reason is shown and nothing changes. Logic and the menu are in
[`Sources/CantripDeleteMessage.swift`](Sources/CantripDeleteMessage.swift).

### Update and rebuild the Cantrip Mac

Open **hamburger menu > Update & Rebuild Cantrip** under **Cantrip Mac** for the selected
saved Mac. The screen shows running/installed build identities, source branch,
local edits, newer commits after **Check for Updates**, and live build output.

**Update & Rebuild** fetches `origin/main`, fast-forwards a clean `main` checkout,
and runs the Mac's existing signed `make app` packaging. It refuses dirty or
diverged source rather than stashing, resetting, or rebasing your work.
**Rebuild Current Source** builds local edits without pulling. Both leave the
current Mac app running; use the separately confirmed **Restart Cantrip** to
activate the installed build and reconnect.

Builds and restart require every Mac tab, queue, and shell command to be idle,
including private tabs. Restart checks again just before quitting; no work is
automatically stopped. The Mac owns the job, so closing or backgrounding
Cantrip Agent does not cancel a build. Reopen this screen to recover progress.
If an acknowledgement is lost, **Retry Pending Request** reuses the saved request
ID, not a new build. Status from the previous connection remains labeled stale
until a refresh succeeds.

Requires a one-time update of both apps and reopening the Mac host to enable
the maintenance API. A source install needs Git access, Xcode tools, and
signing already configured on the Mac. A Mac that installed Cantrip from a
release's disk image shows **Download Update** instead: it downloads and checks
the newest release while tabs keep running, and there's nothing to rebuild. Commands and
paths are fixed by the host, not supplied by the phone. This does not install
Cantrip Agent updates or upload TestFlight builds.

### Cantrip input requests

When a supported agent needs an answer, its question and suggested answers
**extend the normal composer**, sharing one lightly rounded rectangular surface.
Type directly in the **Your reply** field with **Auto** delivery, including images,
or tap a rectangular suggested answer. Long questions and choices scroll within
the extension so the message field stays available. With multiple questions,
use the question-count menu to choose one. There is no separate **Reply in chat**
button or answer form. **View Questions in Chat** in tab actions opens the
conversation, not a modal. Approve/Deny and device-login actions remain inline.
Only **passwords and passphrases** open the **Secure Input** modal.
The same request appears on the Mac and in browser/Cantrip Remote; only the first valid answer is accepted.
Requests expire after ten minutes and are cancelled by Stop, redirect or
execution termination. They do not survive a host restart or replay automatically.

Supported: native Copilot tool permissions/questions, Claude Code permissions/
AskUserQuestion, ACP allow-once/deny, and verified system OpenSSH/`sudo -A`
askpass requests from supported Cantrip-run processes. Existing automatic
permission settings remain in effect; turn **Act on my behalf** off on the Mac
for manual approvals. Private Local remains tool-free. Arbitrary terminal
password prompts and macOS Touch ID/Keychain/TCC dialogs are not forwarded.

Secure input goes to the verified waiting program, not the LLM, transcript,
run journal, command arguments or notification payload. Ordinary question
answers do go to the agent and are saved in chat history: **do not enter credentials in a question or chat**.
Secure text clears when submitted or dismissed. Responses pin the original
saved Mac/tab/request; stale requests fail and uncertain responses are not
retried or silently turned into queued tasks. An older host can still accept
text-only question replies, but attached replies require the updated Mac host.
Explicit Queue/Redirect/Inject delivery remains separate from answering a question.

For GitHub, use **Settings › Tools & sign-ins › GitHub on your Mac › Sign In…**
(it runs in Cantrip Home and opens it), or send `/login github` in any tab. The
Mac's `gh` CLI starts device login; the request shows the GitHub page and
temporary code. GitHub Builds points to the same row when the Mac isn't signed in. Password/2FA stay on GitHub's website, and only
the CLI's successful exit confirms login. The Mac may store the resulting
credential through the normal GitHub CLI credential store.

### Background windows

While agents use Mac apps in the background, a strip above the message box says how many; **Watch**
opens them live. Each has **Open Tab** (**Answer in Tab** while it waits for you), **Show on Mac** and
**Stop**. The same screen is in **Settings > About & Updates > Background Windows**. It is turned on
at the Mac only. See [Background windows](../../docs/agent-windows.md).

### Face ID, Mac Permissions and View Mac

Cantrip Agent requires **Face ID or Touch ID** before approvals, action confirmations,
password/passphrase submission and starting a Mac viewing/control session.
Ordinary question replies in chat do not require biometrics. Biometrics
must be enrolled; authentication cancellation/failure sends nothing. Deny and
Cancel remain available. This is an app-side guard, not a remotely transferable
macOS authorization or device-attested signature.
If Face ID finishes before its system sheet closes, Cantrip Agent waits for the
app to become active before proceeding. Backgrounding or cancelling still
requires fresh authentication.

**Settings > About & Updates > Mac permissions** shows Cantrip's permission status, whether View
Mac is on, and supported Keychain issues, then opens the relevant settings on the Mac. Full Disk
Access needs manual review. Touch ID status refers to the Mac; it cannot be satisfied with phone
Face ID.

**View Mac** is the display icon in the header, beside the menu, in Home and in tabs (on the
iPhone Duo, in the side bar or rail). It opens straight into full screen and asks Face ID; the
status bar, the iPhone Duo's side bar and the home indicator are hidden. It is disabled on the
Mac until someone enables **Allow paired clients to view and control this Mac** in Cantrip
settings on the host; Screen Recording is required for viewing, Accessibility for control. Once
enabled, holders of the pairing token can start sessions; keep that token private. If a session
can't start (or ends), a card says why, with **Keyboard and pointer control** (remembered on
this device; not a session or a permission grant), **Authenticate**, **Mac Permissions** and
**Close**.

Touch works on the Mac: tap to click (or the chosen tap action), double-tap to double-click,
tap with two fingers to right-click, and drag with one finger to drag (move a window by its title
bar, select text, drag a file); a dashed line shows the drag until the next frame does. Pinch to
zoom (up to 4×) and move the zoomed screen with two fingers. Dragging needs Cantrip on the Mac
from this release; on older Macs one finger moves the zoomed screen instead. Click the
destination field or window before typing, sending keys or scrolling. Typed text goes to the
Mac's actual focused field: verify focus before entering a password.

A toolbar drops down from the top: **Close View Mac** (ends the session), **Show/Hide
Keyboard**, the tap action (Click, Double Click, Right Click), Escape, Tab, Return, Delete, the
arrows and scroll (in a menu on narrow screens), **Screen** (Fit to Screen, the display, and
switching between view-only and control, which starts a new session), the time left, and
**Hide Toolbar**, which folds it into a small tab at the top (tap or pull it down to bring it
back). With the keyboard up, each key goes straight to the Mac as you type (keys typed while one
is on its way travel together, in order); nothing typed is shown, suggested or learned on this
device. A hardware keyboard's arrows and Escape work too. The Mac's screen shrinks to stay above
the keyboard.

Sessions use in-memory encrypted snapshots about once a second, with basic
click/right-click/double-click, drag, text, navigation keys and scroll. No images or
typed input are saved by Cantrip/Cantrip Agent or sent to an AI model by this
feature. The receiving Mac app may still store what you type. Keys and frames
are discarded when the view closes/backgrounds. Host leases expire after five
minutes or60seconds without activity; the Mac can stop them immediately.
Layout changes, stale frames and replayed input are rejected.

The viewing key travels over the existing paired transport: use trusted
LAN/Tailscale/HTTPS access. This is not a separately deployed end-to-end relay,
and a third-party TLS-terminating proxy remains in the trust path.

Supported missing-permission/Keychain-read conditions also generate generic
**Cantrip Mac needs attention** notifications under the existing input-alert
setting. Tap to open Mac Access; it never automatically starts capture or
control. The app does not watch every other application's dialogs. Protected
macOS dialogs may block capture/input and still need local interaction.

### Cantrip completion and input alerts

Select a saved Mac, then enable **Settings › Notifications › Cantrip alerts > Completion and
input-needed alerts**. Successful completion of a tab's entire queue sends its
name and a brief final-answer excerpt. Tap the notification to reopen the
correct saved Mac and conversation. Private, stopped and failed runs do not
generate success notifications.

The app icon's badge counts tabs with an alert you haven't looked at yet,
finished or asking. Opening a tab (here, in the Mac's Home window or in the Mac's
panel) clears it from the badge on every device and from Notification Center.
If no badge appears, turn on **Badges** under iOS Settings > Notifications >
Cantrip Agent. Badges need an updated Mac host.

**Cantrip needs your input** alerts contain only a generic notice, not the
question, command, tab title, password or login code. Tapping opens the original
Mac/tab's conversation, with the pending question or secure-input button inline;
it never opens an ordinary-question modal or approves anything. A resolved/expired
request cannot be answered from an old alert. Unsent attention retries are
removed when resolved; previously delivered Apple banners may remain.

Alerts use **Apple push from the Mac**, not background polling. They require
the updated host with an APNs signing key configured at
`~/.config/Cantrip/apns.json` (see the Cantrip remote-control guide), the Apple
Push Notifications capability/provisioning for the app's bundle ID
(`PRODUCT_BUNDLE_IDENTIFIER` in `project.yml`), and a new signed Cantrip Agent build. Debug uses sandbox APNs; Release/TestFlight uses
production. An App Store Connect upload key is not an APNs key.

The setting is per saved Mac, persists while the phone is locked or another
Mac is selected, and requires a connection to disable it before removing that
server. A saved Mac whose pairing token is missing on this phone (for example
after moving to a new iPhone) can be removed without that step: removal forgets
the alert setting on this phone only and never asks the Mac to unregister, which
could stop another phone's alerts. A phone set up from another phone's transfer
or backup gets its own alert registration; alerts that were on resume after you
re-enter that Mac's pairing token. **Check notification setup** shows missing
configuration/provider errors rather than pretending alerts are ready. Mac and
phone need internet; opening the tab still requires your paired LAN/Tailscale
connection. The Mac
must remain running with Remote enabled. Apple delivery and Focus/Lock Screen
settings determine when the alert appears; delivery is not guaranteed.
The tab title and preview pass through Apple and can appear on your Lock Screen.
There is no extra AI summarization request or third-party notification relay.

### Cantrip Tabs widget and Live Activity

Add **Cantrip Tabs** from the Home Screen widget gallery in medium (4x2) or
large (4x4) size. It lists the selected Mac's tabs: needs input first, then
running tabs with a live timer, then finished tabs (**Done**, **Failed** or
**Stopped**) with how long ago they ended. The large size adds each running
tab's current step, subagent count and queued prompts. Tap the widget to open
Cantrip Agent, or tap a row to open that tab.

While any tab is running or needs input, a **Live Activity** shows the same rows
on the Lock Screen and in the Dynamic Island, with a timer for the longest
running tab. It ends about a minute after the last tab finishes and stays on the
Lock Screen for 15 minutes. Turn it on or off with the **Live Activity** switch
in the Tabs list, the hamburger menu, or **Settings > Widget and Live
Activity**. Turning it on while tabs are running starts it right away; iOS
Settings can also disable Live Activities for the app.

The Mac refreshes both with Apple push (widget refreshes and Live Activity
updates), using the same `~/.config/Cantrip/apns.json` key as alerts, and needs
an updated Mac host (`/api/v1/live-status`). iOS budgets widget refreshes, so
the widget can lag by a few minutes; timers keep counting on their own. Away
from the app, the widget reads status over the saved Tailscale URL; a
local-network-only pairing refreshes the widget whenever the app is open.
Private tabs are never included. Tab titles and current steps can appear on the
Lock Screen and are hidden when iOS redacts widgets on a locked device.

### Cantrip on Apple Watch

The **Cantrip** watch app pairs a **3-State Full-Screen Watch Face Mode** with an animated **Pip**
mascot (Starry Plush, Dino Hoodie, or Panda Kitty), **Familiar's full-duplex voice pipeline**
(streaming speech I/O, barge-in, and explicit diagnostics if last-resort turn fallback ever
triggers), and a declarative native SwiftUI **Watch Surface** engine:

- **Full-Screen Companion & Watch Face Mode (default)**:
  - **Wrist Raised (Idle)**: edge-to-edge full-screen animated Pip mascot with zero nav-bar chrome
    or bottom dock panels — tap anywhere on Pip (or press the Action Button) to start Familiar
    full-duplex voice, with a single small Settings icon in the bottom-right corner and crisp
    legibility for the watchOS system clock.
  - **Active Full-Duplex Voice**: Pip stays full-screen and reacts live to listening, thinking,
    and speaking audio levels with subtle concentric ripples, a compact top-left status pill, a
    **Mute** button in the bottom-left corner, and an **End** button in the bottom-right corner.
  - **Urgent Interactive Surfaces**: pending Approve/Deny cards, `ask_user` prompts, and active
    interactive Watch Surfaces take focus cleanly whenever they arrive and glide back to
    full-screen Pip once resolved or dismissed.
  - **Wrist Down (Always-On Display)**: pure OLED black (`#000000`) with ultra-thin clock digits,
    live tab/duplex status line, and a minimal sleepy wireframe Pip when `isLuminanceReduced` is
    active.
- **Familiar Full-Duplex Voice (`URLSessionWebSocketTask`, TN3135-compliant)**: declares
  `UIBackgroundModes: [audio]`, asynchronously activates `AVAudioSession` before opening the
  P-256-signed WebSocket (`networkServiceType = .avStreaming`) across Tailscale and `:10000`
  Funnel failover routes, and routes into Familiar's Dual-Brain streaming voice pipeline.
- **Interactive Approve / Deny on wrist**: whenever Cantrip Home, Familiar, or a
  running tab hits a policy, Spotify, Bitwarden, or command approval gate (or an
  `ask_user` choice prompt), a live card appears immediately with haptics,
  countdown, and locked resolved/expired state so stale approvals cannot be
  double-submitted.
- **Rich native Weather, Places & Cards**: Open-Meteo forecasts (dynamic sky
  card, hourly strip, multi-day range bars), place recommendations, and verified
  Cantrip cards bridge automatically to Apple Watch over duplex and turn-based routes.
- **Dynamic Watch Micro-Spaces (`cantrip-watch`)**: agents can compose new
  interactive Watch surfaces dynamically (KPI stats, key/value, lists, badges,
  progress gauges, live timers, toggles, checklists, steppers, and action
  buttons) with all values grounded in verified tool output.

**Talk to Cantrip** opens the app already listening, then follows Home to the
spoken reply however long it takes (up to 10 minutes), like tapping Pip. Run it
from Siri ("Talk to Cantrip"), the Shortcuts app on the watch (under Cantrip), a
Shortcuts complication, or the Action button on Apple Watch Ultra: **Settings ›
Action Button › Choose Action › Shortcut**, then pick **Talk to Cantrip**.
Pressing it again while Home is still answering brings that reply back instead
of starting over. To keep the app in front through long replies after you lower
your wrist, set **Settings › General › Return to Clock › Cantrip › Custom** to
**After 1 hour**. **Ask Cantrip** is the quick Siri version: it answers in Siri
when Home replies within about 25 seconds ("Ask Cantrip").

Set up: pair Cantrip Agent on the iPhone with your Mac over Tailscale (an HTTPS
`*.ts.net` URL), open Cantrip on the watch and tap **Set up with your iPhone**.
The watch makes its own signing key (kept in the Secure Enclave), and the
iPhone registers it with the selected Mac using its pairing token; the token
never leaves the iPhone. Remove a watch from Cantrip on the Mac.

The watch reaches the Mac through the iPhone's Tailscale URL while it's using
the iPhone's connection. To use it away from the iPhone, turn on the internet
route in Cantrip on the Mac; it serves only the watch's voice requests, each
signed by the watch. Needs an updated Mac host (`/api/v1/voice`,
`/api/v1/watch/devices`).

### GitHub build queue

Open **hamburger menu > GitHub Builds** from Home or any tab to see builds
across the Mac's configured app runners. **Building now** shows active jobs,
followed by one numbered **Build queue** across all apps, including workflows
whose runner is not yet known. Each entry includes the app, workflow run/attempt,
job/current step, branch/commit, elapsed time, and **Open in GitHub**.
The runner list shows online/offline, busy/idle, and when each app was checked.

Queue positions are estimates: jobs with available runners come first, then
jobs waiting for busy runners, then other workflow/offline waits, with stale
entries last. Each group is ordered by workflow creation time, oldest first.
**Up next (estimated)** marks the first eligible job on an online runner; each
entry explains what it is waiting for. Blocked or unknown-eligibility workflows
are not presented as up next. Incomplete, failed, or stale readings suppress
the up-next estimate and never claim an empty queue.

This is read-only and separate from the chat's queued prompts. It does not
change build scheduling: GitHub does not expose a guaranteed cross-repository
execution order, and separate runners can start in parallel.
The aggregate queue uses the existing host endpoint; no additional Mac update
is needed if GitHub Builds already works. The screen refreshes while
open and foregrounded; the Mac contacts GitHub at most once a minute.
Pull-to-refresh reads the latest cached snapshot without bypassing that limit.
Failures keep explicitly stale data rather than claiming the queue is empty.

This feature requires an updated, reopened **Cantrip Mac host** as well as
Cantrip Agent. It uses the existing Remote pairing and the Mac's `gh auth login`;
no GitHub token is entered into or sent to the phone. The host's
`~/.config/Cantrip/github-builds.json` lists app/repository/runner mappings.
See [host setup and permissions](../../docs/remote-control.md#see-github-builds-in-cantrip-agent).
An older host displays an update notice.

---

## Build and run

### Prerequisites

- A Mac running [Cantrip](../../README.md#quick-start) with **Remote control** on (see
  [Connect to Cantrip](#connect-to-cantrip)). The app talks only to Cantrip; it has no
  server of its own.
- **Xcode 26+** (Xcode 27.1 for iPhone Duo support) and XcodeGen (`brew install xcodegen`).
- An **iOS 26+** iPhone or iPad, and an Apple developer account to sign the app. Push
  alerts and background widget and Live Activity updates also need the Push Notifications
  capability (see [Cantrip completion and input alerts](#cantrip-completion-and-input-alerts)).

### Build

```sh
git clone https://github.com/FlyingViet/cantrip.git
cd cantrip/Clients/CantripIOS
xcodegen generate              # creates Hermes.xcodeproj from project.yml (git-ignored)
open Hermes.xcodeproj
```

Before building to a device, set your own signing team (`DEVELOPMENT_TEAM`) and bundle IDs
(`PRODUCT_BUNDLE_IDENTIFIER` for the app and the targets under it: the widgets, the watch
app and the tests) in `project.yml`, then run `xcodegen generate` again. The project is
generated, so settings changed in Xcode are lost on the next generate. Pick your iPhone and
**Run** (⌘R), trusting the developer profile on the phone if asked (Settings → General → VPN
& Device Management). Then pair the app with your Mac as in
[Connect to Cantrip](#connect-to-cantrip).

The iOS app embeds the Apple Watch app. Build or test the watch app alone with the
`CantripWatch` scheme on a watchOS simulator.

### Test

```sh
xcodebuild test -scheme Hermes -destination 'platform=iOS Simulator,name=<iPhone simulator>'
```

The `HermesUITests` scheme runs real-touch UI checks against DEBUG-only fixture screens, and
`CantripWatch` runs the watch tests. [Cantrip's Mac Home window](../CantripGatewayMac/) compiles
`Sources/` and `Shared/` for macOS, so after changing shared code also run `make test` in
`Clients/CantripGatewayMac`. A change that spans this app and the Mac host is one commit.

### Adaptive layouts and iPhone Duo

The app supports portrait and both landscape orientations on iPhone, plus all
orientations on iPad. On iPhone Duo, across every pose (**folded**, **unfolded landscape**, and
**unfolded upright**), Cantrip disables the right vertical column / right rail
(`.toolbarVerticalBehavior(.disabled)` + root status-bar hiding) so the main screen expands to
**100% full width** and collapses the top chrome into **one single inline horizontal row**
(`CantripDuoTopBar`) clear of hardware camera cutouts:

- **Left:** Menu / sidebar toggle (`line.3.horizontal` folded, `sidebar.left` unfolded, carrying
  the working / needs-input badge while closed) + status dot + **time and battery grouped tightly
  on the left**, away from the top-right camera.
- **Center:** Compact live mascot + name on Home Chat (tap to customize), active section title on
  Tasks / Spaces / Artifacts / Builds, or project tab title + live state.
- **Right (clamped clear of the top-right camera):** Optional delivery picker on wide bars plus
  one compact translucent capsule holding the section primary action (`+` / Safari when applicable),
  **View Mac**, **Settings**, and the tab/chat **…** menu.
- **Left navigation & gestures:** Home's sections (Chat, Tasks, Spaces, Artifacts, Builds),
  Background jobs, project tabs, and Skills live in the left drawer/sidebar (`CantripDuoSidebar`),
  never a bottom tab bar. On unfolded Duo the sidebar defaults to **closed** for maximum width;
  **swipe right from anywhere** to open and **swipe left** to close work across both folded drawer
  and unfolded sidebar poses.
- **Interactive Spaces:** Opening a Space switches the top band to the compact left-aligned time &
  battery strip and renders a full-width inline `< Back` + Space title + `Edit` / `Refresh` / `…`
  header clear of the camera.

Regular iPhones keep the classic floating mascot header and compact bottom Home bar; regular-width
iPad windows keep their split navigation sidebar.

All iPhones use one navigation stack and the session drawer, including landscape;
iPad keeps its adaptive split navigation. This stable device-idiom choice avoids
replacing navigation containers as Duo folds. Toolbar placement follows
window-local system traits, not device names or main-screen dimensions.
One navigation detail owns the conversation throughout those changes: folding
does not select another tab, clear an attachment/text draft, or stop voice or a
running reply. Interactive content stays within the system safe area, including
asymmetric insets. Voice mode moves its
microphone beside the reply in wide, short windows without restarting the
conversation; its close button retains a 44-point target.

The deployment target stays **iOS 26**. The project uses the selected Xcode's
SDK, so installing another Xcode alone does not change command-line builds:
check `xcodebuild -version` and `xcodebuild -showsdks` in the build environment.
Build with Xcode 27.1 for Duo support. `project.yml` enables
`AGENTGATEWAY_DUO_SDK` for the iOS 27.1 SDK; the new APIs also have runtime
availability guards. Xcode 27.0 and iOS 26 use the Tabs-left/menu-right header
without Duo-only toolbar APIs. Select the beta per command with `DEVELOPER_DIR`, without changing the
shared Mac's default Xcode or release jobs.

Apple's [Duo preparation guide](https://developer.apple.com/videos/play/tech-talks/111461/)
recommends native split navigation and size-class/safe-area-based layouts.
The Duo simulator, reserved-region APIs, and arrangement containers described
in [adaptive layouts on Duo](https://developer.apple.com/videos/play/tech-talks/111463/)
require **Xcode/iOS 27.1**. The transcript remains one continuous scroll rather
than splitting replies at the fold. This first pass adopts native navigation,
not a separate tabletop composer or queue pane. Before a Duo-specific release,
run it with that toolchain across
open/closed, rotated, partially folded, and Split View configurations, including
an active reply, an unsent image/text draft, the keyboard, and large text.

### Release

TestFlight builds come from the
[`ios-testflight.yml`](../../.github/workflows/ios-testflight.yml) GitHub Actions workflow,
which numbers each build itself (App Store Connect never accepts the same build number
twice). Its triggers and the signing and App Store Connect secrets it needs are in that
file. If the runner lacks the required SDK, dispatch with `-f reserve_only=true`
to record a build number and SHA without running the signing or upload job.
Use that clean revision and number locally, run the same Release launch and
archive checks, and set `testFlightInternalTestingOnly` to `true` in
the export options for an internal-only upload. Never dispatch a second upload
for the same archive.

To install a build without TestFlight, publish it to the Mac's over-the-air page and
install it from Home's [Builds](#cantrip-home) tab.

## Local speech recognition

**Parakeet EOU 120M** is the default speech-input engine. It downloads its
Core ML assets from FluidAudio's Hugging Face repository on first use, then
transcribes microphone audio entirely on the device. Settings shows download
and compilation progress.

Choose **Apple Speech** in Settings for the no-download fallback. The fallback
sets `requiresOnDeviceRecognition`, so microphone audio is never intentionally
sent to Apple's servers. Parakeet and Qwen release their loaded models before
the other engine starts, limiting peak memory on iPhone.

### Reply voice

Settings › Voice & Alerts › **Voice engine** picks who reads replies aloud in turn-by-turn voice mode:

- **System** (default): the voice chosen under Reply voice. No download.
- **Phonon**: a neural voice made on the device, on the Neural Engine and CPU. Tap **Download model**
  (135 MB), then **Juniper** or **Harper** to select it and hear a sample. English only.
- **Qwen3**: a neural voice on the GPU, with an 808 MB or 1.5 GB download.

Nothing downloads by itself, and the system voice speaks until the chosen one is ready or when it
fails. Choose System to go back; **Delete model…** frees the space. Full duplex, the Apple Watch and
Windows have their own voices and don't follow this setting. The comparison behind Phonon is in
[docs/reply-voice-evaluation.md](../../docs/reply-voice-evaluation.md).

### Dictation final pass

EOU 120M only shows live partials. While you talk, `DictationSession` cuts the
audio at pauses and transcribes each finished phrase with **Parakeet TDT 0.6B
v2** (punctuated, cased English), so only the last phrase remains when you
release. Each phrase then goes through:

1. **CTC vocabulary boosting** (`VocabularyBoostingSession`, CTC 110M) with up to
   200 names, judged one replacement at a time so a term never replaces
   ordinary words that do not sound like it.
2. **Deterministic cleanup** (`DictationText.finalize`): fillers and stutters,
   self-corrections of times, numbers, weekdays and months ("at 2, actually 3"),
   FluidAudio inverse text normalization behind a guard ("another one" and list
   ordinals stay words), clock times and money formats, name casing, and spoken
   "first, second, third" lists.
3. **Apple Intelligence edits** (when available, four words or more): the
   on-device model returns find-and-replace edits with the tab title, the last
   messages and only the names that sound like the dictation. Guardrails reject
   edits that add words, repeat or drop content, swap in an unrelated name, or
   change more than a third of the text. The composer swaps in the result only
   if you have not edited it, with **Undo**; voice mode waits up to 1.2 s.

Names come from your Mac (`/api/v1/voice/vocabulary`), the iPhone's Contacts
(asked once after your first dictation; ranked by how often the Mac saw you
talk to each person), and fixes you make before sending: a corrected name is
boosted next time and an unusual misspelling fixed twice is replaced
automatically. Everything stays on your devices. The models (about 560 MB)
download once on Wi-Fi or from **Settings → Dictation**, load from disk in about
half a second, and are released while the neural voice speaks. **Settings →
Dictation** shows the words, the last dictation's stage timings and its live,
model and final text, and a **Test dictation speed** run that synthesizes sample
sentences on the device.

---

## Voice quality

The default iOS voices sound robotic. For near-Siri quality, download a **Premium** voice once: **iOS Settings → Accessibility → Spoken Content → Voices → English → (pick one)**. The app auto-uses the best installed voice, or choose it in **Settings → Reply voice**. *(Apple reserves the actual Siri voice from third-party apps; Premium is the closest usable option.)*

## Action Button / Shortcuts / Siri

Once installed, Cantrip Agent adds a voice shortcut to the Shortcuts app that you can
assign to the **Action Button** (Settings → Action Button → Shortcut). Siri also runs it:
*"Hey Siri, talk to Cantrip Agent"* (or *"Ask Cantrip Agent"*). One trigger opens the app in
voice mode and starts listening. On Apple Watch, **Talk to Cantrip** does the same from Siri,
Shortcuts and the Ultra's Action button (see [Cantrip on Apple Watch](#cantrip-on-apple-watch)).

---

## Troubleshooting

| Symptom | Fix |
|---|---|
| **Can't find the Mac on the local network** | Allow Local Network access for Cantrip Agent (iOS Settings → Privacy & Security → Local Network), keep the phone on the Mac's network, and check that **Remote control** is on in Cantrip on the Mac. |
| **Doesn't connect away from home** | Save the Mac's Tailscale URL when pairing (after `tailscale serve --bg http://127.0.0.1:8765` on the Mac), and keep Tailscale connected on the phone. Without Tailscale, use a direct address. |
| **Pairing token missing, or the Mac rejects the token** | Open the Mac in **Settings › Macs**, tap **Re-enter Pairing Token** and paste the current token from Cantrip's Settings › Remote control. Regenerating the token on the Mac disconnects every paired device. |
| **A feature says to update the Mac** | Update and reopen Cantrip on the Mac; new app features need a host that reports them. |
| **No alerts** | Use **Settings › Notifications › Check notification setup**; the Mac needs an APNs key in `~/.config/Cantrip/apns.json` and Cantrip must stay running. |
| **Widget doesn't update away from the app** | The widget refreshes over the saved Tailscale URL; a local-network-only pairing updates it only while the app is open. |
| **Parakeet cannot start** | Open Settings → Voice and retry model preparation, or select the fully on-device Apple Speech fallback. |

---

## Security

- The pairing token gives **full control of that Mac's agents** (they can run tools and
  shell commands); treat it like a password. It lives in this device's **Keychain**, for
  this device only, and never in this repository. **Regenerate** on the Mac disconnects
  every paired device.
- On the local network and direct-address routes, requests run inside TLS 1.2 with a
  pre-shared key derived from the pairing token, so they're end-to-end encrypted without
  certificates. Over Tailscale, Serve proxies HTTPS to Cantrip's loopback port. Plain HTTP
  is accepted only on loopback, for simulator development.
- Sends and other changes are never replayed automatically after a connection failure, so
  a lost acknowledgement can't run a prompt twice.
- Face ID or Touch ID is required before approvals, password/passphrase input and starting
  a View Mac session. Secure input goes to the waiting program, never to the model, the
  transcript or a notification.
- Location is off by default; when on, it goes only to the paired Mac with that message.
