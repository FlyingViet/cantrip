[User Guide](README.md) / Spaces & Familiar

# Spaces & Familiar

**Familiar** (`Clients/CantripFamiliar/`) is a personal-agent iPhone and iPhone Duo app that pairs
with your existing Cantrip Mac host. Instead of developer tabs, terminals, and build logs, it puts
three things front and center:

1. **Chat (first tab):** A calm 1:1 personal conversation with Familiar featuring live previews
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

### iPhone Duo Adaptation & Space Auto-Scaling

- **Native Duo navigation:** On an iPhone Duo (iOS 27.1/27.2 SDK), Familiar follows Cantrip's Duo
  HIG—actions live in the single edge bar (native vertical bar when folded or unfolded landscape;
  app-drawn thumb rail when unfolded upright), while **Chat / Today / Spaces** and **Pinned Spaces**
  live in the unified left menu (slide-in drawer when folded, persistent sidebar when unfolded
  landscape, overlay sidebar when unfolded upright). Inside a Space, Back stays top-left and Space
  actions move to the Duo rail with no black bars.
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
