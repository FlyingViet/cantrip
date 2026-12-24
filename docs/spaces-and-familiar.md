[User Guide](README.md) / Spaces & Familiar

# Spaces & Familiar

**Familiar** (`Clients/CantripFamiliar/`) is a personal companion for iPhone and iPhone Duo that
pairs with your Cantrip Mac. It has three parts:

1. **Suggestions:** proposals from the Proactive Scout (and any Home reply or scheduled task) in
   any area of your life or work. Nothing runs until you approve a card. **Approve** starts the
   work on the Mac (`accept`) and the card then shows its outcome. **Edit** changes the prompt
   before approving, **Later** snoozes, **Dismiss** sets the topic cooldown and **Never suggest
   this** mutes the topic. Approval doesn't skip Cantrip's own confirmation for sending messages,
   spending money, placing orders or booking.
2. **Dashboard:** tiles built from the records of five Home trackers (daily briefing, bills,
   follow-ups, interviews, trips) and the Mac's Home [views](views.md). Missing or unread trackers
   show an empty or unavailable state, never sample data. Account numbers and confirmation codes
   are hidden.
3. **Companion:** chat and full-duplex voice with Familiar, which uses Cantrip Home's tools and
   context. Cards and tiles can be handed to it.

On iPhone, Home lists the three parts with Back at top left. On an unfolded iPhone Duo,
Suggestions and Dashboard are on the left screen and the Companion on the right, split at the
fold. Spaces open in Cantrip Agent.

## Personal bots

The paired owner creates a bot with `POST /api/v1/agents/bots`. The Mac creates
a Specialist Agent, not a project tab. Its UUID is also its persistent session
ID. Existing specialists are not converted. The app uses the regular sessions
API for conversation, the profile PATCH for identity, and authenticated
`GET|POST /api/v1/agents/{id}/bot` for owner controls. The Foundation wire
contract is `FamiliarBotWire.swift`. The pairing credential represents one
trusted owner; do not distribute it as a guest login.

- **Memory:** The user edits the bot's notebook explicitly. Notebook mutations
  require its current revision. Notes are stored in the protected agent
  document, not in the agent index or the global memory library. Clearing a
  note changes future prompts, not text already sent. Detection of sensitive
  input is a precaution, not a password manager.
- **Routines:** With Home enabled and Cantrip running on the Mac, the task
  scheduler runs daily/weekday routines in the selected time zone even when
  Familiar is closed. Hidden runs inherit bot policy and return their summary
  to the owning conversation. Low-disk watches use the trigger engine, with
  one-hour deduplication. Swipe to remove a routine. Background notifications
  and Familiar push registration are both required for delivery to a phone.
- **Collaboration:** Linking grants reciprocal handoffs; unlinking stops future
  requests. A handoff sends the entered brief to the recipient, not a transcript.
  Team consultations use only the shared request and room context, without the
  bot's private memory, direct messages or tools.
- **Pages and skills:** Request a self-contained `cantrip-space` Page in chat.
  The owner may grant another bot read-only access to its saved state. Bots
  cannot replace another Page's code, bind arbitrary tools or delete Pages.
  Skills are explicitly saved prompt workflows, not global CLI skills. Run a
  skill under the receiving bot's permissions. Revocation applies to future
  use; it cannot retract a previously delivered brief or result.
- **Files:** `cantrip-artifact` accepts `title` and `text` in a bot conversation.
  The host assigns a UUID and writes inert text (32 files per bot, 16 KiB each).
  Use Files to read or share a draft. No shell, unrestricted filesystem,
  dedicated graphical desktop, script execution or shared browser profile is
  granted. Those require a separately isolated execution service.
- **Apps:** Connectors must be enabled and the provider must offer an authorized
  account for this Mac. The grant must include the bot and the bot's own mode
  must also permit the operation. Mutations require one-time approval. The
  existing broker prohibits account access in unattended task runs. OAuth and
  Keychain are the credential boundary; bots cannot read passwords, contacts
  from a vault, or payment cards. No provider sign-in is performed by installation.

The bot API stays on the host; the Familiar app no longer shows bot controls (the earlier bot
and island UI is on branch `feature/familiar-island`).

### iPhone Duo Adaptation & Space Auto-Scaling

- **Native Duo layout:** The compact header shares the camera-safe band with time and battery.
  Unfolded, Suggestions and Dashboard scroll on the left pane and the Companion keeps the right
  pane, split at the hinge. Folded, Familiar uses the iPhone layout.
- **Space auto-scaling:** Every Space loads `-webkit-text-size-adjust: 100%`, responsive layout
  classes (`.grid`, `.duo-split`, `.stage`, `.table-wrap`), live Duo posture & hinge crease metrics
  (`window.cantrip.viewport` + `data-posture` / `data-layout` / `--viewport-w` / `--fold-w` /
  `--pane-a-size` / `--pane-b-size`), and an automatic anti-overflow refitter so wide tables or
  hardcoded fixed-pixel elements scale cleanly on the folded outer display and restore crisp 100%
  scale when unfolded.

### Displays in a voice call

In full-duplex voice, Familiar's screen shows what you asked for while the voice says the short version:

| Ask | On screen |
| --- | --- |
| A recipe or how-to | Ingredients and steps, with the current step marked. "Next", "go back", "repeat", "what is step 4" or a tap moves it. |
| The weather | The forecast, with the same numbers as `cantrip weather`. |
| "Start a 10 minute pasta timer" | A live countdown. Pause, resume, add or remove time, restart and cancel by voice or tap. It keeps counting and alerts with the app in the background. |
| Uber Eats | Restaurants, a menu with photos, and the cart with every fee, the tip and the total as Uber Eats returns them. Results are for the city or address you say, or else where your phone is with Share location on, and name it; with neither, it asks. Placing an order always asks you first. |
| "Open my workout Space" | The saved Space. |
| Things to do, places to go | A list grouped the way the answer is, with times, prices and links to tap, then a map with a pin for each place. |
| Anything else with several items or figures | A list, checklist, comparison, facts or schedule, composed for that answer. |

Work a call can't answer at once (research, sending something, a Space) goes to Familiar's own chat: the request and the whole
answer are there to read afterwards, and nothing is added to Cantrip Home. Familiar passes on what needs code or the Mac itself.
Say "ask Cantrip Home" to send something there instead; its answer still comes back to Familiar's chat.

The mascot set in Cantrip stands for the call: it listens, thinks and speaks, moving with your voice and then its own. It
dozes while the microphone is muted and holds still with Reduce Motion or Low Power Mode. Beside a display it sits small in the
dock, or in the voice half of an unfolded Duo.

Outside a call the same mascot stands on Familiar's home screen, in its top bar and above the chat. Its pose follows the
conversation: it thinks, searches, works and writes with the reply, looks curious when it waits for your answer, frowns at an
error and sleeps while the Mac can't be reached.

The last few displays stay reachable as chips. On an unfolded iPhone Duo the display fills one half and the voice the other.

The layouts are made of general blocks, and what the voice model is told about them lives on the Mac
(`Sources/Cantrip/VoiceDisplay/VoiceDisplayCatalog.swift`). A new kind made of those blocks needs no app update: an app
that doesn't know a kind draws its blocks. The app says it draws displays with `"displays": 1` in `session.start`; other
clients, and the Watch, get none.

When the call hands a question to Cantrip, the Mac composes the display from the answer's own Markdown
(`AnswerDisplay.swift`): headings name groups, bullets become rows with their link, tables stay tables, "label: value"
bullets become facts and everything else is text. Nothing is added, so an answer of a kind nobody planned for still gets a
fitting display. It appears just before the voice sums it up, and the map joins it once its places are found. The whole answer
is also added to Familiar's chat, even when the call has ended by then; private chats never give or get one.

What the voice model draws itself follows the same rules: a row's link stays a link only if a tool returned that exact
address, and the map's pins, addresses and hours come from MapKit and OpenStreetMap, never from the model. What blocks can't express (a
calculator, a game, a chart to play with) becomes a Space, in its usual sandbox.

## Spaces (`cantrip-space`)

Whereas [Views](views.md) render fixed native card blocks from read-only bindings, **Spaces** let
Home build arbitrary interactive tools (trip planners, checklists, habit trackers, calculators,
boards) that run inside a hardened offline `WKWebView`.

### Security model

- **Strict offline CSP:** `default-src 'none'; connect-src 'none'; form-action 'none'` served from
  a per-Space `cantrip-space://` origin. Spaces cannot make external network requests or navigate
  away; explicit user taps on safe `http(s)`, `mailto:`, or `tel:` `<a href>` links open externally
  in the OS browser or handler while keeping the Space sandboxed.
- **Code edits are attended-only:** Only attended Home chat can create, edit, pin, or delete a
  Space's HTML/CSS/JS, plus the project tabs you allow (below), which can't delete, pin or unpin.
  Unattended background runs can only send `statePatch` updates to keep an existing Space's data
  fresh while you sleep.
- **Read-only data bindings:** `data` uses the same verified `HomeViewSource` rules as Views
  (read-only MCP tools, agent policy checks, private-server tagging).
- **Confirmation-gated actions:** Calling `cantrip.action.run(id)` or `cantrip.chat.ask(prompt)`
  presents a native iOS alert outside the WebView; the Mac returns HTTP `428` if `confirmed: true`
  is omitted.

### The `cantrip-space` block

```json
{
  "id": null,
  "name": "Trip Planner",
  "subtitle": "Tokyo & Kyoto",
  "icon": "airplane",
  "accent": "#4C9DFF",
  "pinned": true,
  "html": "<div class=\"stack\">...</div>",
  "css": "",
  "js": "const s = cantrip.state.get(); ...",
  "initialState": {"items": []},
  "data": {"trips": {"records": "<task UUID>"}},
  "actions": [
    {"id": "replan", "kind": "ask", "label": "Re-plan Day 3", "prompt": "Re-plan day 3 for rain."}
  ],
  "refresh": {"everyMinutes": 30, "afterTasks": []}
}
```

- Editing a Space by `id` updates only supplied fields, bumps `bundleRevision` (triggering live
  hot-reload on Familiar), and preserves user state.
- Updating state only: `{"id": "<space UUID>", "statePatch": {"key": "value"}}` (null removes a key).
- Stored in `~/.cache/Cantrip/home/spaces.json` (`0600`).

### Publishing from a project tab

A project tab you allow publishes its own Spaces, so finished work doesn't wait for Home. It's off
for every tab. Turn it on, or off again, in **Home, Spaces, Tabs That Can Publish** (iPhone, iPad and
the Mac's Home window). Allowing a tab also takes **Allow** in a dialog on the Mac's own screen (from
away, answer it with View Mac), because an agent on the Mac can read the pairing token; removing one
takes effect at once. Agents still run as your macOS user, so this stops a tab from using Cantrip to
allow itself, not a program that rewrites Cantrip's files or clicks the dialog.

```sh
cantrip space publish '{"id":"<space UUID>","bundlePath":"board.html","css":"","js":""}'
cantrip space publish board.json      # or - for stdin; --json prints the result as JSON
cantrip space list
cantrip space history <space UUID>    # who published each revision, newest first
```

- It takes the JSON of the `cantrip-space` block and makes the same checks: schema, data sources,
  actions (which still ask before they run), and `bundlePath` inside
  `~/Library/Application Support/Cantrip/home/spaces/` with no `..`, outside path or link that leads out.
- It prints the page and state revisions before and after.
- An allowed tab can't delete, pin or unpin a Space, or change the agent that owns it.
- Cantrip finds which tab is calling from the process that connects, never from the request.
- Allowed tabs are told how to publish with each message. Home sees which tabs they are.
- Each Space keeps who published its last 30 revisions, when, and what changed: **History** in the
  Space's … menu. Repeated state updates by one publisher count as one.
- The permission is kept in `~/Library/Application Support/Cantrip/home/space-publishers.json`
  (`0600`). If that file can't be read, no tab may publish.

### Client bridge (`window.cantrip`)

Every Space loads Cantrip's bundled iOS & iPhone Duo UI kit CSS (`.stack`, `.row`, `.grid`,
`.duo-split`, `.stage`, `.table-wrap`, `.card`, `.kpi`, `.btn`, `.btn-primary`, `.pill`, `.input`,
`.list`, `.bar`) and `window.cantrip`:

- `cantrip.viewport.get()` / `onChange(fn)` / `refit()` — live iPhone/Duo dimensions, posture
  (`compact|folded|unfolded|book|tabletop`), layout (`single|wide|split-horizontal|split-vertical`),
  safe-area insets, and active hinge division crease geometry.
- `cantrip.state.get()` / `set(patch)` / `replace(obj)` / `onChange(fn)` — persisted on the Mac and
  synced with optimistic concurrency (`stateRevision`).
- `cantrip.data.get(name)` / `refresh()` / `onChange(fn)` — read-only sources resolved on the Mac.
- `cantrip.action.run(id, input?)` — confirmation-gated `ask`, `runTask`, `open`, or `refresh`.
- `cantrip.chat.ask(prompt)` — confirmation-gated handoff to Chat.
- `cantrip.haptics.impact('light'|'medium'|'heavy')`, `cantrip.haptics.notify(...)`,
  `cantrip.toast(msg)`.

### Spaces API

- `GET /api/v1/home/spaces[?revision=]`
- `GET /api/v1/home/spaces/<id>` — supports opt-in `X-Cantrip-Space-Data: compact` (`?spaceData=compact`),
  `X-Cantrip-Bundle-Revision: <rev>` (`?bundleRevision=<rev>`, omitting unchanged HTML/CSS/JS with
  `bundleUnchanged: true`), and `X-Cantrip-Space-Revalidate: 1` (`?revalidate=1`, immediate
  stale-while-revalidate when tool data is older than 5 seconds; defaults to on for cold opens).
- `POST /api/v1/home/spaces/<id>/state` (`{"patch": {...}, "stateRevision": "..."}`)
- `GET /api/v1/home/spaces/<id>/data`
- `POST /api/v1/home/spaces/<id>/refresh` — coalesces onto any in-flight refresh, reuses warm pooled
  MCP relay connections for read-only tool sources, and omits unchanged bundle HTML/CSS/JS when
  `X-Cantrip-Bundle-Revision` (`?bundleRevision=`) matches or `?dataOnly=1` / `?includeBundle=0` is sent.
- `POST /api/v1/home/spaces/<id>/pin` (`{"pinned": true|false}`)
- `POST /api/v1/home/spaces/<id>/actions/<actionID>` (`{"confirmed": true, "input": "..."}`)
- `DELETE /api/v1/home/spaces/<id>`
- `GET /api/v1/home/spaces/<id>/history` — who published each revision
- `GET /api/v1/home/spaces/publishers` — the tabs that may publish; `POST` with
  `{"tabID": "...", "allowed": false}` removes one; `true` asks on the Mac's screen and answers 202 with
  `asking` until someone answers (the Spaces list reports `publisherCount`)

## Proactive Suggestions & Scout (`cantrip-suggestion`)

Any attended Home reply, scheduled task, or the built-in opt-in **Proactive Scout** can post a
suggestion to Familiar's **Suggestions** via a fenced `cantrip-suggestion` block:

```json
{
  "topicKey": "flight-clash-dec10",
  "category": "travel",
  "title": "Flight overlaps Thursday 3 PM sync",
  "summary": "Your departure window starts 45 min before your recurring sync.",
  "whyNow": "Confirmation arrived in Mail 12m ago.",
  "urgency": "high",
  "expiresInHours": 24,
  "private": true,
  "action": {"kind": "ask", "label": "Draft reschedule", "prompt": "Draft a message moving Thursday's 3 PM sync."}
}
```

- **Requests stay whole:** `action.prompt` is all the approved work gets to see, so it is saved and
  sent whole, up to 6,000 characters (the same as a handoff). A longer one is refused and the model is
  asked once to shorten it; it is never cut. Over their limits, the title (80), summary (360),
  `whyNow` (200) and button label (60) end after a whole word with "…".
- **No nagging:** Deduplicates active/snoozed items by `topicKey`. Dismissing sets a 7-day topic
  cooldown; choosing *Don't suggest this topic* permanently mutes it until unmuted in Settings.
- **Privacy & push budgets:** Proactive Scout runs through Cantrip Home's background runner, so the
  [Privacy Gate](privacy-and-memory.md#decide-where-home-requests-run-privacy-gate) and Agent Policy
  apply automatically. Only `urgency: "high"` items outside quiet hours and within `dailyPushLimit`
  send a push notification, and `"private": true` items redact all details from APNs.
- **Familiar APNs isolation:** Familiar registers its own APNs topic
  (`com.itzhoang.cantrip.familiar`) via **Settings → Notifications** using the same team-wide
  `~/.config/Cantrip/apns.json` key (routing to sandbox or production based on the build's
  `embedded.mobileprovision` `aps-environment` / `CantripPushEnvironment`). Familiar chat replies,
  Bitwarden/policy approval prompts, and high-urgency Scout suggestions route exclusively to
  Familiar subscribers with an independent app badge, while Cantrip tabs and Cantrip Home push only
  to `com.itzhoang.hermbot`.
- Stored in `~/.cache/Cantrip/home/suggestions.json` (`0600`).

### Suggestions API

- `GET /api/v1/home/suggestions[?revision=]`
- `POST /api/v1/home/suggestions/<id>/accept` (optional `{"prompt": "..."}` replaces an `ask` or
  `createSpace` prompt, up to 6,000 characters; the list reports `supportsEditedApproval: true`)
- `POST /api/v1/home/suggestions/<id>/dismiss` (`{"muteTopic": false, "cooldownDays": 7}`)
- `POST /api/v1/home/suggestions/<id>/snooze` (`{"hours": 3}` or `{"until": "..."}`)
- `POST /api/v1/home/suggestions/unmute` (`{"topicKey": "..."}`)
- `POST /api/v1/home/suggestions/config`
- `POST /api/v1/home/suggestions/scout`
