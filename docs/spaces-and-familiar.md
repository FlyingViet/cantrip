[User Guide](README.md) / Spaces & Familiar

# Spaces & Familiar

**Familiar** (`Clients/CantripFamiliar/`) is a personal-agent iPhone and iPhone Duo app that pairs
with your existing Cantrip Mac host. It opens to chat. Tap the top-left menu or swipe right
to reach Today, Team, Spaces, Connect and your agents. Use More for Settings and New Space.

1. **Chat:** Tap the waveform to talk or type to send a message. The conversation includes live previews
   (Agent Chrome live preview cards, streaming reasoning steps, folded progress notes, pinned
   subagents, inline MCP Apps, Mac image previews, rich cards, and Space launch cards) and queued
   messages (queue follow-ups while Familiar works, delivery mode override, Send now, Remove, and
   Stop-to-pause / Resume).
2. **For You / Today (Proactive Suggestions):** Timely, grounded proposals from the built-in opt-in
   **Proactive Scout** or any scheduled Home task, with one-tap actions, snooze, dismiss cooldowns,
   and topic muting—alongside pinned Spaces and live-preview native View thumbnails.
3. **Spaces (Self-Built Interactive Mini-Apps):** Custom HTML/CSS/JS views your agent builds and
   edits on your Mac and launches directly inside Familiar—with no iOS rebuild or app update—plus
   an adaptive grid of live-preview native Cantrip View thumbnails.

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

### Reproduce the checks

Run `Scripts/cantrip-verify run macos-specialist-agents`, `familiar-suite`
and `familiar-duo-layout` separately. For the opt-in paired test, use a fresh
temporary directory for both `HOME` and `CFFIXED_USER_HOME` **on the test host
only**, a random UUID for `FAMILIAR_BOT_FIXTURE_TOKEN` and an unused loopback
port for `FAMILIAR_BOT_FIXTURE_PORT`. Run `swift test -j 3 --filter
FamiliarBotSimulatorHost/testPairedSimulator`. The host uses isolated stores
and a deterministic reply backend. Never point this test at a paired Mac.

In `Clients/CantripFamiliar`, generate the project, lease the iPhone and set
`TEST_RUNNER_FAMILIAR_BOT_FIXTURE_URL` to the loopback URL and
`TEST_RUNNER_FAMILIAR_BOT_FIXTURE_TOKEN` to the same temporary UUID. Run
`xcodebuild test -scheme CantripFamiliarUITests -destination "id=$UDID"
-parallel-testing-enabled NO -only-testing:CantripFamiliarUITests/FamiliarBotUITests`.
Create `finish-bot-qa` inside the scratch host directory to end the fixture
and release the simulator. Inspect the three `bot-*` XCTest attachments.

### Island home

Familiar opens on a 3D island (`Clients/CantripFamiliar/Sources/Island/`, RealityKit
`RealityRenderer` drawn on demand). Pip (named after Cantrip's assistant) and every bot without
coding access walk around as villagers; tapping a villager or its name tag opens that bot's
existing chat (long press opens voice). On an unfolded Duo the chat opens right of the fold with
the island left. Each bot's look comes from its role (finance, travel, home lab, music, career,
garden, food, fitness) or a look generated from its ID, and can be edited per device.

- **Town:** every group chat (not 1:1s) from the Mac's Team rooms is a building on its own lot,
  styled by its lead bot's role. Names are templates on bot names (`{lead}'s Workshop`), so a
  rename updates the sign. Chats with fewer than 5 messages are building sites with a crane.
  Tapping a building walks its members in, then opens the room: the 3D room left of the fold and
  the group chat right on an unfolded Duo, the room above the chat on iPhone. The newest speaker
  gestures. Free lots read "Your next group chat builds here" and open the new-room sheet.
- **Level:** from team-chat messages counted on the Mac. `FamiliarTeamRoom.messageTotal` is a
  running count that outlives the 120-message history trim (older Macs fall back to the stored
  messages). Thresholds are in `IslandTown.levelThresholds`; each level opens one more lot.
- **Themes:** Island settings (the sliders button on the status card) switches between Village
  and Pip's Fest (`IslandTheme`, stored per device). Both show the same bots, buildings, lots and
  level; only the art and place names change (`{lead}'s Bunker`, `Camp {lead}`, …). In the Fest,
  Pip's main stage stands where the lighthouse is and the plaza is a dance floor. After dusk the
  neon floor and lasers come on and everyone dances (Pip spins at the stage); from 10 PM to 8 AM
  it is a silent disco: blue floor and screen, headphones, 💤 on venue signs. Dancing alone
  renders at 15 fps.
- **Grass and trees:** blade grass in both themes. A Metal compute pass bends one merged blade
  mesh (`IslandGrass`, a RealityKit `LowLevelMesh`) with two wind waves plus the push of every
  walker and their fading trail, so grass parts around bots and springs back within 2.5 s. It
  only runs inside a drawn frame: when nobody moves and the trail has faded, drawing stops and
  the last pose stays. Grass keeps off the plaza, paths, lots, props and the toys. Trees have
  fuller leaf-textured canopies.
- **Beach toys:** volleyball (net and ball), a sandcastle and a swim ring on the near-left beach,
  each with a tag naming who is playing (`Ledger & Tinker · volleyball`) or saying nobody is.
  Bots sometimes wander over in the day. Drag a toy's tag onto a bot (or its tag) to invite them;
  VoiceOver offers "Invite … to play" actions instead. Volleyball bumps the ball over the net
  (keep-ups alone), the castle gets patted, the ring floats. After dusk play stops and the toys
  stay where they were left; the ball's resting spot is saved on the device.
- **Round-ups and autonomy:** Familiar notifications go through Pip. Each bot (and Pip) has an
  autonomy in Island settings → Getting your attention: *Knock when urgent* (default; an urgent
  note notifies at once), *Round-ups only* (notes wait for Pip) or *Quiet* (notes stay in the
  app). The Mac keeps it (`FamiliarRoundUps`, `~/.cache/Cantrip/home/familiar-roundups.json`;
  `GET /api/v1/familiar/roundups`, `POST /api/v1/familiar/roundups/autonomy`, owner token only).
  Every Familiar notification spends HomeSuggestions' one daily budget: at most `dailyPushLimit`
  (3) a day and none in quiet hours (10 PM–8 AM). Whatever can't notify is held: the 8 AM
  round-up carries every held note as one notification, and the 10 PM round-up is shown in the
  app only (it starts quiet hours) and leaves the notes for the morning. A note belongs to the
  bot that owns the task that produced it; anything else is Pip's.
- **Sky:** sun position from the local clock and location; the location is used only in memory,
  only when already authorised, rounded to 0.1°, and falls back to Santa Clara, CA. After dusk the
  lamps light up and bots go home; Pip stays out.
- **Performance:** the display link runs at up to 30 fps only while a villager moves, sleeps until
  the next stroll, and stops completely when the island is hidden or the app leaves the
  foreground. `IslandFrameMeter` logs frames to the `island` category of the Familiar subsystem.
- **QA:** `-FamiliarIslandTime HH:mm` fixes the clock; `-FamiliarIslandHold YES` (Debug only) keeps
  villagers still to measure idle cost. The fixture seeds two group chats through the real team store. `FamiliarIslandSimulatorHost` is the opt-in
  loopback fixture (`FAMILIAR_ISLAND_FIXTURE_PORT`/`_TOKEN`, scratch `HOME`, stop file
  `finish-island-qa`); run `FamiliarIslandUITests` with `TEST_RUNNER_FAMILIAR_ISLAND_FIXTURE_URL`/`_TOKEN`.

### iPhone Duo Adaptation & Space Auto-Scaling

- **Native Duo navigation:** The compact header shares the camera-safe band with time and battery.
  Navigation slides in when folded and can sit beside chat when unfolded. Wide windows support
  pinning a Space, canvas or shared context beside chat. Full-screen Spaces keep Back at top left.
- **Space auto-scaling:** Every Space loads `-webkit-text-size-adjust: 100%`, responsive layout
  classes (`.grid`, `.duo-split`, `.stage`, `.table-wrap`), live Duo posture & hinge crease metrics
  (`window.cantrip.viewport` + `data-posture` / `data-layout` / `--viewport-w` / `--fold-w` /
  `--pane-a-size` / `--pane-b-size`), and an automatic anti-overflow refitter so wide tables or
  hardcoded fixed-pixel elements scale cleanly on the folded outer display and restore crisp 100%
  scale when unfolded.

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
  Space's HTML/CSS/JS. Unattended background runs can only send `statePatch` updates to keep an
  existing Space's data fresh while you sleep.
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

## Proactive Suggestions & Scout (`cantrip-suggestion`)

Any attended Home reply, scheduled task, or the built-in opt-in **Proactive Scout** can post a
suggestion to Familiar's **For You** feed via a fenced `cantrip-suggestion` block:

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
- `POST /api/v1/home/suggestions/<id>/accept`
- `POST /api/v1/home/suggestions/<id>/dismiss` (`{"muteTopic": false, "cooldownDays": 7}`)
- `POST /api/v1/home/suggestions/<id>/snooze` (`{"hours": 3}` or `{"until": "..."}`)
- `POST /api/v1/home/suggestions/unmute` (`{"topicKey": "..."}`)
- `POST /api/v1/home/suggestions/config`
- `POST /api/v1/home/suggestions/scout`
