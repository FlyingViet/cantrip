[User Guide](README.md) / Remote control

# Control Cantrip from another device

Remote control uses the **same live sessions on your Mac**. Cantrip Agent
(formerly AgentGateway) is an iPhone/iPad client; another Mac can use Cantrip's
**Remote** tab. A browser
can use the host's web client through Tailscale Serve.

Long user prompts appear as compact plain-text previews. Choose **Read full
prompt** to page through the complete text; the browser reader also offers
**Download all**. Preview limits do not truncate submitted text. The host
prepares memory context and encodes transcript responses off the UI thread.
Requests remain single messages, and uncertain sends are still never
automatically replayed.

## Automatic Remote interface updates

Mac Remote and the browser client detect host interface changes through their
existing session polling. A content-based `uiRevision` changes with the host's
HTML, styles or scripts, not with ordinary chat updates or an unchanged restart.
The page reloads automatically when connected and idle on the latest output.
Typing, text composition, active submissions, tab dragging, history loading and
open dialogs (including Secure Input and View Mac) defer the reload. Reading
older history also defers it until you return to the latest output.

The selected chat, ordinary drafts in other tabs, delivery mode and pending
question reply target survive the reload. Replies are never resent automatically;
an expired question draft cannot silently turn into a new task or an answer to
another question. Failed-action warnings remain visible. Secure fields, sign-in
codes, pairing tokens and transcripts are not copied into reload state.
Ordinary drafts are temporarily stored in this browser tab's `sessionStorage`,
bound to a fingerprint of the current pairing and consumed once after loading.
Unpairing clears that state. If it cannot be saved, the current page stays open
and shows an error rather than risking draft loss.
Controls briefly lock during navigation so a new submission cannot race the
reload. A navigation timeout restores the original controls and drafts; a
host returning the old interface pauses automatic refresh to avoid a loop.

The host must run the updated build. Pages opened before this feature need
**one initial reload** to acquire the update detector; subsequent interface
updates are automatic. The same host-served fix covers Mac Remote without a
separate client rebuild. Older hosts without `uiRevision` keep normal polling.

## Fallback Remote URL & Cloudflare Access Service Tokens

Each paired Mac profile supports an optional HTTPS **Fallback Remote URL** (for
example, an authenticated tunnel at `https://cantrip.example.com`) and optional
Keychain-stored Cloudflare Access Service Token headers (`CF-Access-Client-Id`
and `CF-Access-Client-Secret`), editable anytime under **Settings › Macs ›
[Mac] › Edit Fallback Remote & Access…** on Cantrip Agent iOS, Familiar iOS, and
Cantrip Home Window (macOS) without unpairing or losing history, Saved copy, or
Outbox items.

- **Ordered failover & sticky routes:** Requests automatically try routes in
  priority order: **Home LAN / Bonjour → Primary Remote (e.g. Tailscale) →
  Direct address → Fallback Remote**. On route failures (transport drop,
  timeout, invalid response, or HTTP `502`/`503`/`504`), Cantrip fails over
  immediately and sticks to the working route so subsequent requests do not
  re-pay dead-route timeouts.
- **Automatic failback:** On `NWPathMonitor` network path changes and calm
  periodic `GET /health` probes, higher-priority routes (Home LAN or Primary
  Remote) are probed in the background and promoted back after two consecutive
  healthy replies without interrupting active traffic.
- **Strict credential scoping & redirect protection:** Access Service Token
  values are stored per server profile in Keychain (`AfterFirstUnlockThisDeviceOnly`,
  never in `UserDefaults`, Saved copy, logs, or exports) and attached **only**
  to requests matching the exact configured HTTPS fallback `(host, port)`.
  Changing or clearing the fallback host removes any previously saved token
  unless a new token is entered for the new host. Automatic HTTP redirects are
  disabled on remote HTTP and duplex-voice WebSocket sessions so credentials
  never cross origins.
- **Cloudflare Access error handling:** HTTP `302` login redirects, `403` Access
  denials, and HTML sign-in pages surface a clear actionable Access Service Token
  error instead of a JSON decoding error, pausing queued Outbox prompts with
  their existing `clientMessageID` intact until the token is updated or a
  higher-priority route recovers.

## Persistent Private Local tab

**Private Local** is always present in the host's tabs and its paired Remote
clients. **Local means self-hosted, not limited to the Cantrip host computer.**
The model server can run on your NAS, another computer or another server you
control. The connection is **Cantrip Agent/Cantrip Remote -> Cantrip Mac ->
your self-hosted LLM server**. Its identity, history and self-hosted route survive
restarts. It cannot
be closed, cleared, unlocked or converted into a cloud-backed tab. It is separate
from the older **Private mode**, which disables saving and hides a tab from Remote.
Replies render Markdown like other tabs on every client (the Mac, the browser,
Cantrip Agent and Windows), while streaming and after. Images are never loaded:
each shows its description ("Image not loaded: ..."), and the Mac previews no
image files a reply mentions.

1. Run a trusted Ollama installation, or an OpenAI-compatible server such as
   oMLX, LM Studio or mlx-serve, on your chosen server and install a model
   there. The server must be reachable from the Cantrip Mac.
2. Right-click **Private Local** on the Mac, or open the tab's three-dot menu in
   Mac/browser Remote, and choose **Private Local Settings**. Cantrip Agent has the
   same action in its chat menu and tab actions.
3. Choose the **Server API** (**Ollama**, the default, or **OpenAI-compatible**),
   set the server's base URL, choose **Load server models**, and select an
   installed model. Set context tokens and the
   optional system prompt, then save while idle.

The phone never calls the model server directly: its paired connection controls the Mac.
Use HTTPS for another machine, for example `https://llm.your-tailnet.ts.net` or
`https://your-server.example/ollama`. LAN hostnames/IPs and reverse-proxy base
paths are supported with HTTPS and a trusted certificate. A Tailscale Serve
HTTPS URL lets you keep the service private without exposing it publicly.
Plain HTTP is accepted only on loopback (for example `http://127.0.0.1:11434`);
that address still means the Cantrip Mac, not the phone. URL credentials,
query parameters, fragments and automatic redirects are rejected. Normal TLS
certificate validation remains enabled.

For an **OpenAI-compatible** server the base URL includes its API version path,
for example `https://llm.your-tailnet.ts.net/v1` or `http://127.0.0.1:8000/v1`;
Cantrip appends `/models` and `/chat/completions` and streams the reply
(server-sent events, including `reasoning_content` thinking). No API key is
sent. Those servers set their own context size, so the saved context tokens
apply to Ollama only.

Ollama's installed model list and local architecture metadata are checked on
the **configured server** before each prompt. Cloud-tagged models and Ollama
cloud aliases are rejected. An OpenAI-compatible server has no architecture
metadata, so Cantrip requires the model in its `/models` list and relies on the
address rules above and on the server being yours. Missing models or a stopped
server fail visibly without using Copilot, Claude, Codex, or any cloud fallback.
With **Read-only tools** off (the default), tool calls in a reply stop the run
without executing anything. Settings use revision checks so another device cannot overwrite a stale form.
Loading models never submits a conversation or downloads a model.

The tab supports **text chat**, not attachments, plus optional **read-only
tools** (below). Shell/slash commands are treated as text; the shell, Council,
ambient context, shared memory injection/logging and cross-tab continuity
digests are disabled.
Auto delivery queues locally; Redirect and Stop remain available. The transcript
uses plain text rather than fetching Markdown images or opening model-generated
links. Drafts are isolated by tab, and no private completion summaries go to APNs.
On-Mac dictation requires on-device recognition.

History and durable run events remain on the Mac with user-only file permissions;
context is bounded when sent to the model, even though saved history is retained.
Choose a context size supported by the model and available memory. This is **not
incognito or additional encryption at rest**: the Mac account, backups and paired
devices can access the saved conversation. Prompts and selected history are sent
to your configured server for inference; that server's own logging/storage policy
also applies. Only configure a server you control and trust, not a gateway that
forwards inference to a managed cloud provider. A URL alone cannot prove server
ownership. This tab has its own transport (native Ollama or OpenAI-compatible
chat completions); the global Local Model backend's settings, API key and tools
are not reused.

### Read-only tools

Turn on **Read-only tools** in Private Local Settings (OpenAI-compatible servers
only) to let the model look things up with the read-only tools of Cantrip's MCP
servers (Settings > MCP Servers), for example "summarize my messages from a
contact" with a mail or messages server. Each server has its own switch; with
none chosen, every available server is used. The settings list every server's
allowed tools and the tools left out.

- A tool is offered only if its name has no word that can change something
  (create, update, delete, send, run, execute, fill, install, click…), the server
  doesn't mark it as writing or destructive, and either its name reads (search,
  get, list, read, find, status, query…) or the server declares every one of its
  tools read-only. Anything unclear is left out. Password, browser, file, form and
  build servers (Bitwarden, agent Chrome, forms, Xcode, reverse engineering) are
  never offered. A call to anything else is refused and shown as a failed step;
  nothing runs.
- Tools run on the Mac through Cantrip's MCP relay, with each server's own
  sign-in, tool limit and per-tab switch. Results go only to your self-hosted
  model, never to a cloud model. A service server (shown with its address)
  sends your query to that service, as it does from other tabs.
- Small servers' tools go with every request; larger ones are listed by name
  and loaded when the model asks (`search_tools`), to keep requests small.
- A reply may take up to 25 tool steps, then must answer. Each result is cut to
  16,000 characters, and older results are left out first to stay within the
  context window. Tool steps show in the transcript like other tabs.
- Turning tools on starts the tab fresh (a divider): earlier messages stay visible
  but aren't sent to the model, since earlier "I don't have access" replies made
  it skip its new tools.
- While tools are on, the original default system prompt ("You have no tools")
  is replaced by one that describes them; a custom prompt is kept and the tool
  rules are added after it. The rules include today's date and time zone (date
  only, so the server's prompt cache lasts the day).
- Each reply's tool calls (names and arguments, not results) are saved with it,
  and later requests replay them before that answer. Shown as plain text, earlier
  answers were repeated instead of looked up again.
- With [code mode](code-mode.md) on, a reply also gets `run_tool_script`: one
  program chains these same read-only tools (with the same refusals), and only its
  result counts against the context window.

Both native apps need updated builds and the host must reopen to activate it.
The paired API advertises `isLocalPrivate`/`supportsPrivateLocalSettings`, with
`GET/POST /api/v1/sessions/{id}/private-settings` and read-only
`GET /api/v1/sessions/{id}/private-models?baseURL=...&api=...`. The configuration's
`api` is `"ollama"` or `"openai"`; a save that omits it (clients from before the
choice) keeps the saved API, and so does a model list without `api`.
`tools` is `{"enabled": bool, "servers": [names]}` (`servers` absent = every
server); a save that omits it keeps the saved one. Read-only
`GET /api/v1/sessions/{id}/private-tools[?refresh=1]` returns `servers`, each with
`name`, `tools` (allowed), `excluded`, `onDemand`, `tokens`, `service` (the host a
service server sends queries to), `problem` and `blocked`.

## Per-tab backend, model, effort and context window

Choose **Model Settings** in the Mac/browser Remote tab's settings menu
(the three dots). Cantrip Agent exposes the same controls in the chat menu and
tab actions. On the host Mac, right-click a local tab and choose **Model
Settings**. These controls apply to **Copilot**, **Claude Code**, **Codex** or
**Antigravity** with Council mode off; they do not reconfigure ACP servers.
Claude Code, Codex and Antigravity tabs pick a model and effort (no context tier).
Claude Code's models are listed as `opus — Opus 5.5`: the ID, then the name the
CLI gives it. In the API each of `models` has an optional `displayName` holding
that text (ACP profiles put their name there); clients show it in place of the
`id`, and selections and saves still use the `id`.

**Backend** picks what the tab runs on: the Mac's backend (the default), or
Copilot, Claude Code, Codex or Antigravity for this tab alone. The model list
switches to that backend's, with the model the tab last picked there. The next
message runs on it and continues the conversation (the backend gets the recent
history); at a usage limit the tab moves to the Mac's backend first, then the
usage-limit backups. Cantrip Home always runs on the Mac's backend, and a tab's
child tabs start on its backend.

In the API, `GET .../model-settings` adds `backend` (the backend these settings
are for), `ownBackend` (the tab's own, absent when it follows the Mac's),
`macBackend`, and `backends`: each choice's `id` (the backend's name, such as
`Claude Code`), `label`, `available` (false when its CLI isn't installed) and
`note` (not installed, signed out, at its usage limit). `backends` is empty when
the tab can't choose; `backendUnavailableReason` says why it can't change now
(the tab is working, Council mode). `GET .../model-settings?backend=Claude%20Code` (or
`?backend=mac`) returns the settings the tab would have on that backend without
saving anything; its `revision` is still the tab's. `POST` takes an optional
`backend` (a name, or `null` for the Mac's): with only `revision` it changes the
backend and keeps the tab's model there, and with `usesDefaults` (and the model
fields) it saves the backend and its model together, checked against that
backend's models. Each session in the tab list also has `backend` (where it
runs) and `hasOwnBackend`.

Turn off **Use Mac defaults** to save a model, reasoning effort and context tier
for just that tab. **Fast**, **Standard** and **Deep** lead the model list: a
tier runs the backend's model for it (see
[Backends](backends.md#ask-for-a-model-tier-instead-of-a-model)), and keeps its
level on a usage-limit backup. In `GET .../model-settings`, `models` starts with
the tiers (ids `fast`, `standard`, `deep`, each with its current model's
efforts and no context tiers), so older clients offer them too, and `tiers`
lists what each runs now (`id`, `label`, `model`, `modelLabel`, `effort`,
`note`). Save a tier as the `model` with `contextTier` `""`. The choices come from the paired Mac's model list for its
backend, not the phone's account. Unsupported effort/context combinations cannot be saved.
**Refresh models** refreshes account metadata only; **Reload settings** discards
the form's draft and reads the current tab settings. Catalog failures retain the
cached options and display the error. Standard/Long numbers are input budgets;
the separately labeled advertised maximum is not a promise of total context
for each tier. Long context can have different costs.

Save only when the tab, its queue and persistent shell are idle. The host
rechecks at save time and rejects stale revisions, so another device's changes
cannot be overwritten by an old form. Other tabs and the Mac's global defaults
are unchanged. Settings survive reopening the tab/app. Returning to **Use Mac
defaults** removes the tab override.

The next prompt uses the new settings. The visible transcript is preserved;
Copilot starts a fresh runtime using Cantrip's recent-history continuity, not
the old model's entire internal context. Claude Code restarts its process and
resumes the same conversation. No running prompt is stopped or
replayed. Both apps need updated builds; the Mac must be reopened to activate
the paired `GET/POST /api/v1/sessions/{id}/model-settings` endpoint.

## Usage limit fallback

The same **Model Settings** screen has a **Usage limit fallbacks (all tabs)**
section: the backups, in order, the Mac moves a run through when the backend
and model it's on report a plan usage limit (see
[Backends](backends.md#fall-back-when-a-backend-hits-its-usage-limit)). Each
backup is a backend with the model and effort it runs, and a backend can be
listed again with another model, the Mac's own backend included. In the
browser/Mac Remote, **Add a backup** appends one ("Antigravity with another
model" for a backend that's already there), the arrows reorder them and
**Remove** drops one. It is Mac-wide, so each change saves right away,
separately from the tab's Save. A backup at its limit shows when it can be used
again, the section names every limited backend and model, and **Try every
backend again** clears them all. Cantrip Agent (iPhone, Duo) and the Mac's Home window keep the same
section in **Settings › Models**, since it's for every tab, not in a tab's Model Settings.

`GET /api/v1/usage-fallback` returns `backends` (the chain's backends in the
order tried, a backend twice when it's listed twice; `[]` = off), `entries` (the
same chain as `{backend, model, effort}`, `""` = the backend's default, plus
read-only `label` and, when that backup's backend or model is at its limit,
`limitedUntil` and `limitedUntilLabel`), `backend` (its first entry, `""` = off,
for older clients), `primary` (the Mac's backend), `choices` (`id`, `label`;
never the Mac's own backend; backends with a model picker add `models` (`id`,
`label`, `efforts`), `defaultModel`, `defaultModelID` and `defaultEfforts`),
`primaryChoice` (the Mac's own backend in the same shape, to list it again with
another model; `null` without a model picker), `limited` (whole backends:
`backend`, ISO `until`, `untilLabel`), `limitedModels` (model quotas at their
limit, whose backend's other models still run: `backend`, `scope`, `label` such
as "Gemini 4 Argon" or "Opus models", `until`, `untilLabel`) and `revision`.

`GET /api/v1/policy` returns the [agent policy](privacy-and-memory.md#set-what-agents-may-do)
as `policy` (`revision`, `enabled`, `rules`, `projects`, `privateTerms`,
`imports`, `conflicts`, `backstops`, `privacyGate`), `summaries` (a one-line description per
rule ID), `file`, `loadError`, `namedCommands` and `privacyClassifier` (the
[Privacy Gate](privacy-and-memory.md#decide-where-home-requests-run-privacy-gate)'s
classifier: `address`, `model`, `from` = `own`, `privateLocal` or `none`,
`problem`, `log`). Every paired client can show
it; approvals for ask rules arrive as the usual input requests. `POST` takes the
`revision` it read and one change: `{"enabled": true|false}`, `{"rule": {…}}`
(adds or replaces a Mac-wide rule by `id`), `{"removeRule": "id"}`,
`{"setRuleEnabled": {"id", "enabled"}}`, `{"policy": {"enabled", "rules",
"projects", "privateTerms"}}` (a client that leaves out `privacyGate` keeps the
Mac's), `{"privacyGate": {…}}` (the whole section), or `{"privacyRoute":
{"task": UUID or null, "route": "auto"|"local"|"cloud"|"cloudWithPrivateTools"}}`
(a task's or, with `null`, Home chat's own route). It returns the new snapshot; a stale revision
gets `409`, an invalid rule `400` with the reason, an unknown rule `404`.
Imports and the CLIs' deny lists stay under Cantrip's control.
`POST /api/v1/policy/privacy-test` asks the classifier one made-up coding
question and returns `ok`, `address`, `model`, `latencyMs`, `route`,
`probabilities` and `error`. A Home request's user message carries the gate's
decision as `privacy` (`route` = `local`, `cloud`, `redactApprove` or `offline`,
`mode`, `applied`, `label`, `detail`), added a moment after the message appears.

`POST` takes `{"revision", "entries": [{"backend", "model", "effort"}]}` to
replace the chain (a model the backend lists and an effort that model takes;
the read-only fields may be sent back), `{"revision", "backends": [...]}` to
replace only the order, `{"revision", "backend"}` to replace only its first
entry (`""` turns every backup off), or `{"revision", "resetLimits": true}` to
clear every backend's and model's limit. With `backends`, a backend's entries
are reused in order and any it lists fewer times stay after it, so a client
that knows only backends never collapses a backend's models. A stale revision
gets `409`. `400` answers an unknown backend, a backend and model listed twice
(a default model counts as the model it runs, `defaultModelID`), the Mac's own
backend running its own model, and the Mac's own backend as `backend`. Macs
from before the chain don't send `backends`; treat `backend` as a chain of one.
Macs from before per-model backups send no `primaryChoice` or `limitedModels`,
and refuse a backend listed twice. Session lists and `/api/v1/ready` include
`supportsUsageFallback`; older Macs answer `404`, and clients hide the section.

## Model tiers

The same **Model Settings** screen has a **Model tiers (all tabs)** section in
the browser/Mac Remote: pick a backend, then for each tier the models it tries
in order, each with its effort, with Copilot's token prices beside each model.
Changes save right away, Mac-wide, separately from the tab's Save; **Reset**
returns a tier to Cantrip's defaults. Cantrip Agent and the Mac's Home window edit it in **Settings ›
Models › Model tiers**, and their tab Model Settings list Auto, then the tiers, then the
models grouped by tier.

`GET /api/v1/model-tiers` returns `tiers` (`["fast", "standard", "deep"]`),
`backends` (Copilot, Claude Code, Antigravity, Codex: `id`, `label`, `models`
the backend offers with `id`, `label`, `efforts` and Copilot's `price` text,
and `cells` per tier with `tier`, `label`, `choices` (`model`, `effort`, and
read-only `label`, `offered`, `price`), `isDefault`, and what it runs now:
`model`, `effort` and `note` when it skipped a model) and `revision`. `POST`
takes `{"revision", "backend", "tier", "choices": [{"model", "effort"}]}` (1-5
distinct models the backend offers, each with `""` or an effort it takes;
read-only fields may be sent back), `{"revision", "backend", "tier", "reset":
true}` or `{"revision", "reset": true}` for every cell. A stale revision gets
`409`; an unknown backend, tier or model, a repeated model, or a tier listed as
a model gets `400`. Session lists and `/api/v1/ready` include
`supportsModelTiers`; older Macs answer `404`.

Usage-limit backups accept a tier as their `model` too (`choices[].models`
lists the tiers first, labeled with what they run), and `GET
/api/v1/copilot/usage` adds `tiers`: runs, tokens and cost per tier today and
over 7 days.

## Mac settings

Everything you can change about the Mac itself is one list the Mac serves, so
Cantrip Agent (iPhone, Duo, Watch), the Mac's Home window, Cantrip's own Settings window,
the browser Remote and Windows draw the same settings on the same pages: Macs
(Remote control, ports, pairing token, Apple Watch route), Models (default
backend, Act on my behalf, each backend's model, effort and permissions), Tools
(the OpenAI-compatible API, CLI paths), Home & tabs (Cantrip Home, background
jobs, child tabs, default folder, idle Copilot tabs, link previews), Memory
(vault, consolidation, document and calendar context) and About (View Mac,
storage upkeep, simulator pool). Changes save as you make them and other
devices showing Settings refresh within seconds. Model tiers, backups, MCP
servers, skills, the agent policy and secrets keep their own screens.

In the browser Remote (and the Mac's Remote tab), open a tab's menu and choose
**Mac Settings**; sections that open as their own screen elsewhere expand in
place there.

Some settings only change at the Mac: CLI paths and folders (a phone can't
browse the Mac), Remote control itself, View Mac access, and making an
OpenAI-endpoint key (it's shown once). Paired devices show them read-only.
Cantrip's Settings window on the Mac also shows the app's own settings there:
the ⌥Space interface, panel opacity, attaching the screen, voice mode, Open at
login, sharing this Mac's location, and **Show Pairing Code**.

A change from a paired device that could cut it off (the HTTP port, the direct
port, **Replace Pairing Token**) applies for 60 seconds: the device asks you to
keep it once it's back over the new route, and if it can't reach the Mac, the
Mac undoes the change by itself.

`GET /api/v1/settings` returns `version` (1), `revision`, `mac`, `local` and
`pages` (`id`: `macs`, `models`, `tools`, `home`, `memory`, `location`,
`appearance`, `about`; `title`; `sections` with `id`, `title`, `footer`,
`link` (open as its own screen, with `summary`) and `fields`). A field has
`key` (the `cantrip config` name), `type` (`toggle`, `choice`, `integer`,
`port`, `number`, `text`, `path`, `secret`, `action`, `info`), `label`, `help`
and `value` (secrets send `isSet` instead), plus as needed `choices`
(`value`, `label`, `disabled`), `min`/`max`/`step`, `unit`, `format`
(`percent`), `placeholder`, `zeroLabel` (port 0, e.g. Automatic),
`visibleWhen` (`{key, values}`: show while that field's value is one of them),
`readOnly` with `readOnlyReason`, `guarded`, `destructive`, `confirmation`
(ask before an action), `multiline`, `maxLength` and `tone` (`warning`/`error`
on info lines). `pending` (`id`, `keys`, `summary`, `secondsLeft`,
`revertsAt`) is a guarded change waiting to be kept.

`POST` takes `{"revision", "changes": {key: value}}` and returns the new
manifest; nothing is saved unless every change is valid (`422` with `fields`:
`{key: reason}`), and a stale revision gets `409` with the current manifest in
`settings`. `{"action": key}` runs a button and may return `result`
(`message`; `copy`, text to copy once; `link` with `qr`; `pairingToken` after a
paired device replaces the token, which it saves before keeping the change).
`{"keep": id}` keeps a guarded change and `{"revert": id}` undoes it now; a
second guarded change while one waits gets `409`. Session lists and
`/api/v1/ready` include `supportsSettings` and `settingsRevision`, which moves
whenever a setting changes. Requests from Cantrip's own windows on the Mac
carry a per-launch `X-Cantrip-Local-Key` and get `local: true`.

## Shared MCP servers

`GET /api/v1/mcp` lists the [shared MCP servers](extensions-and-skills.md#share-mcp-servers-with-every-backend):
each with `name`, `remote`, `oauth`, `relayed`, `enabled`, `disabledBackends`,
`source`, `address`, `tools` when limited, `credentials` (whether a header or
environment credential is in the Mac's keychain, never its name or value) and
`state` (`phase`, `message`, `expiresAt`, and the waiting sign-in `page` with a
`screenshot`), plus `revision`; `?tab=<id>` adds that tab's `tabDisabled`.
`POST` takes `{"action", "name"}` with `connect`, `approve`, `decline`,
`cancel` or `signOut`, or `setEnabled` (`enabled`), `setBackend` (`backend`,
`enabled`) or `setTab` (`tab`, `enabled`), and returns the list. Sign-in tokens
never leave the Mac.

## Backend status

Cantrip checks that each agent CLI (Copilot CLI, Claude Code, Antigravity,
Codex) is installed and signed in: on launch, every 30 minutes, right after a
run fails with a sign-in error, and on Check Now. The checks never call a model:
`claude auth status`, Codex's app server `account/read` (else `codex login
status`), `agy -p /usage` and Copilot's account lookup, each with a time limit
so a slow CLI on a loaded Mac can't hold anything up. Results are kept in
`~/.cache/Cantrip/backend-status.json`, so a tab never waits for a check.

A backend that a check finds signed out (confirmed by a second check) is
skipped by routing, usage-limit backups and scheduled Home runs, which start on
their backup instead, until a check finds it signed in. It sends one alert (a
push with `kind: backendStatus`, plus a Mac notification) and one more when it's
back; running out of quota alerts the same way. A check that can't tell (a
timeout, an unexpected answer) never takes a backend out of routing.

`GET /api/v1/backends` returns `backends`, each with `id`, `name`, `state`
(`ready`, `signedOut`, `outOfQuota`, `notInstalled` or `unknown`), `summary`,
`path`, `version`, `signedIn`, `account`, `authMethod`, `plan`, `quota`
(`name`, `usedPercent`, `resetsAt`), `limitedUntil`, `lastSuccessAt`,
`lastAuthError`, `checkedAt`, `checking`, `unavailable`, `problem` and `signIn`
(`mode`, `command`, `hint`, `message`; while a sign-in runs its `url` and a
device sign-in's `code` or a pasted-code one's `codeEntry`; and
`offersTerminal` once a pasted-code one ended without signing in). It also returns `github`, the Mac's GitHub CLI sign-in on github.com
from `gh auth status --json hosts`: `state` (`signedIn`, `needsSignIn`,
`signedOut`, `notInstalled` or `unknown`), `host`, the active account's `login`
and `scopes`, every account (`login`, `active`, `valid`, `scopes`), `checkedAt`
and `checking`. Never a token or where it's kept. The Mac checks it on launch,
every 30 minutes, after `/login github` ends and on `check`.
`POST` takes `{"action": "check"}` (optionally with an `id`, or `"github"` for
just the GitHub sign-in),
`{"action": "signIn", "id"}`, `{"action": "submitSignInCode", "id", "code"}` or
`{"action": "cancelSignIn", "id"}`. Copilot CLI and Codex (`mode` `deviceCode`)
sign in with their device flow, whose link and code every client shows. Tokens
and keys never leave the Mac.

Claude Code and Antigravity (`mode` `pasteCode`) sign in from any paired client
with a link and a pasted code. `signIn` with `"method": "code"` runs
`claude auth login --claudeai` (the subscription, never API billing) or
`agy login --no-browser`, the same binary Cantrip runs turns with. `codeEntry`
goes from `starting` to `waiting` with the `url`; the person opens it on any
device, signs in and pastes the code its page shows; `submitSignInCode` hands
it to the CLI (`checking`), and a check confirms the sign-in. A code the CLI
asks for again goes back to `waiting`. The code goes only to the CLI's input:
no reply, log or saved file has it, and nothing the CLI prints is passed on but
the link. One sign-in runs per backend. It ends with a message and
`offersTerminal` when the code is refused, it's cancelled, the CLI prints no
link within a minute, or 15 minutes pass. `"method": "terminal"`, and a `signIn`
without a `method` (clients from before pasted codes), open Terminal on the Mac.
A code sent while none is waited for gets `409`.

### Keeping the CLIs up to date

With **Keep the CLIs up to date** on (Settings › Tools & sign-ins › Command-line
tools, or Settings › Backends; on by default), Cantrip runs each CLI's own
update (`copilot update`, `claude update`, `codex update`, `agy update`) every 6
hours between 9 AM and 9 PM, never within 20 minutes of a Home task's run. A run
that fails because its CLI is too old for its service ("no longer supported",
"upgrade required") updates that CLI at once, and **Update now** does it on
request at any hour. A backend with a run going waits for it; Copilot doesn't,
because it downloads new versions beside the one that's running.

After an update Cantrip reads `--version` and runs the backend's check above.
If the new version doesn't answer, or loses a sign-in that worked before,
Cantrip goes back to the old version: Claude Code's `~/.local/bin/claude` link
to its `versions/` folder and Codex's `standalone/current` link to its
`releases/` folder are pointed back, and Antigravity's single binary is restored
from a copy (an APFS clone in `~/.cache/Cantrip/backend-updates/`) taken before
it updated. It alerts like a sign-out does, and tries that backend again a day
later. Copilot keeps its own versions, so a Copilot version that fails its check
is reported but stays. Results are kept in `~/.cache/Cantrip/backend-updates.json`,
each attempt is logged in Cantrip.log (`backend-update:`), and Home's Upcoming
lists the next check. Cantrip for Windows does the same for the CLIs on its PC,
without going back.

Each backend in `GET /api/v1/backends` has `update`: `state` (`idle`, `waiting`
or `updating`), `message` (what the last update did, "Updated 2.1.322 →
2.1.332", or what it waits for), `at` (when it finished), `outcome` (`updated`,
`upToDate`, `rolledBack` or `failed`), `auto` and `canUpdate`; the reply also
has `autoUpdate` and `updateInterval` (seconds). `{"action": "update", "id"}`
starts or queues an update and answers with a `message`. Older Macs leave these
out, and clients then show no Update now.

## Start fresh

**Start Fresh**, next to **Model Settings** in the same menus, keeps a tab and
its visible history but gives the next prompt a new model session with no
earlier turns (see [Sessions](sessions-and-council.md#start-fresh-but-keep-the-history)).
`POST /api/v1/sessions/{id}/start-fresh` takes no body and returns the session,
whose messages then end with a `freshStart` divider. Cantrip Home's chat starts
fresh the same way (its **More** menu, or **Start Fresh** beside Tasks while Home
is open on the web page); Home keeps its memory, tasks and instructions. It
returns `409` while the tab runs, has queued work or a running shell, and for
Home's background runs and the Muse tab. Sessions
advertise `supportsStartFresh`, and `repeatedErrorMessageID` names an error row
that repeated the previous error, where clients offer Start Fresh and Change
Model.

## Delete a message

`POST /api/v1/sessions/{id}/delete-message` with `{"messageID": "<UUID>"}`
deletes that message's prompt and reply everywhere the Mac keeps them (see
[Sessions](sessions-and-council.md#delete-a-message)) and returns the session.
It returns `400` for any other body, `404` when the message is gone and `409`
while the tab runs. Sessions advertise `supportsDeleteMessage` and list
`deletedMessageIDs` (the tab's last 500); clients drop those messages from any
history pages they cached, so a deletion on one device reaches the others. Any
later message whose `replyTo` referenced a deleted message has its excerpt
scrubbed to `[deleted message]`.

## Reply to a specific response

Sessions advertise `supportsMessageReplies`. `POST /api/v1/sessions/{id}/messages`
accepts an optional `"replyTo": {"messageID": "<UUID>", "quote"?: "<string>", "sourceSessionID"?: "<UUID>"}`
field referencing an earlier message in the tab (or a message inside a non-private
child tab of that tab when `sourceSessionID` is provided). The host validates the
referenced message, saves a sanitized `replyTo` summary (`messageID`, `excerpt`,
optional `author`, `sourceSessionID`, `quote`) on the user message, and passes
the referenced response or selected passage to the backend model as context. It
returns `400` on malformed fields and `409` when the referenced message is no
longer available.

## Continue a failed run

A run that fails or times out in a conversation waits for the user instead of
retrying (see [Sessions](sessions-and-council.md#continue-a-failed-run)).
Sessions advertise `supportsContinueFromMessage`, and `continuableMessageIDs`
lists the error rows that offer **Continue**: each failed run's latest error,
empty while the tab runs. `POST /api/v1/sessions/{id}/resume` with
`{"messageID": "<id>"}` continues that run — the same run when it's the tab's
latest, otherwise a new run with the original request — and returns `202` with
the session. It returns `400` for a malformed ID, and `409` with a reason while
the tab runs, while the Mac is offline, or when the row no longer offers
Continue. Without a body, `resume` keeps resuming the tab's paused run
(`canResume`), so older clients' **Resume** still works.

## Tab terminal

**Terminal** in Cantrip Gateway for Mac and Windows opens the tab's persistent
shell: the same one as the Mac panel's terminal mode, so `cd`, exports and
history carry across devices, and the agent's own commands appear in it too.
Sessions advertise `supportsTerminal` (false for Private Local) and
`terminalBusy` while a command, yours or the agent's, runs.

- `GET /api/v1/sessions/{id}/terminal?from=<end>&epoch=<epoch>` returns
  `epoch`, `start`, `end`, `text`, `reset`, `isRunning`, `agentCommandRunning`,
  `history` (the last 50 commands) and `workdir`. `text` is the output after
  `from`; when the client's place was cleared or trimmed (the Mac keeps about
  60,000 characters), `reset` is true and `text` is everything the Mac kept.
  Poll from the reply's `end` and `epoch`.
- `POST …/terminal` with `{"command": "<one line>"}` runs it. While a command
  runs, the line goes to that command's input.
- `POST …/terminal/interrupt` sends Control-C (or stops the run when only the
  agent's command is running), `…/terminal/clear` empties the output (a new
  `epoch`) and `…/terminal/restart` restarts the shell. They take no body.

Every reply is the terminal tailing from the request's `from` and `epoch`.
Malformed commands return `400` and Private Local returns `409`. The terminal
is a line-based shell without a TTY, so full-screen programs such as `vim` or
`top` aren't supported. Pairing already allows `!` shell commands, so the
terminal grants no new access.

## Remote approvals and secure input

Cantrip, Mac/browser Remote and Cantrip Agent display questions, approvals and
other non-secret actions **inline in the conversation**. Ordinary questions use
the normal chat composer with **Auto** delivery, including attachments, or the
suggested-answer buttons. Select **Reply in chat** when several questions are
waiting. Explicit Queue/Redirect/Inject modes keep their existing meaning.
**View Questions in Chat** opens the conversation; it does not open a modal.
Only **passwords and passphrases** use the **Secure Input** modal, opened by
**Enter password securely**. Requests belong to the original tab and execution, accept one response
only, and expire after ten minutes. Stop, redirect, privacy changes and backend
termination invalidate pending requests. Another device's answer removes the
request on refresh. Requests and secrets are not restored/replayed after a crash.

| Request | Supported behavior |
|---|---|
| Copilot SDK tool permission | Approve once or deny when tools are enabled and **Act on my behalf** is off. Read permissions retain the existing policy. |
| Claude Code permission / AskUserQuestion | Stdio permission requests and questions wait for a response. Questions are answered sequentially. |
| Copilot ACP permission | Offered `allow_once` / `reject_once` options only; no implicit always-allow fallback for an interactive answer. |
| Password/passphrase or SSH confirmation | Verified `/usr/bin/ssh`, `ssh-add`, `ssh-keygen`, and `sudo -A` children of Cantrip `!` commands or native Copilot/Claude/Codex processes use the secure askpass channel. |
| GitHub login / provider 2FA | Run `/login github` in an idle non-private-local tab, or choose **Sign in to GitHub on Mac** in tab actions. Open the fixed GitHub device-login page and enter its temporary code. GitHub handles password/2FA; Cantrip waits for `gh` to confirm success. |
| macOS Touch ID, Keychain or TCC dialog | Not intercepted or auto-approved. Use the Mac's required authorization UI. Phone approval is not a replacement for macOS authorization. |

**Act on my behalf** and provider-specific automatic permissions are preserved.
Turn automatic actions off to require tool approvals. Read-only Council seats
remain read-only; the Private Local tab gets read-only tools only, and only when switched on. Codex's approvals for
commands, edits and MCP tools arrive as ordinary approval requests. Arbitrary
programs, manual persistent-terminal input, and arbitrary OAuth callback flows
are not covered by this bridge.

Secure fields are separate from ordinary chat. Non-secret questions and their
answers become normal saved conversation turns and are sent to the agent;
**never enter passwords in ordinary chat**. Secure answers go through the authenticated connection directly to an
OS-verified askpass requester, not to the model, transcript, journal, command
arguments or push payload. The broker verifies user, executable, process
ancestry and the current execution before sending a response. Background
children from an older turn cannot claim credentials for a newer turn.
SSH uses askpass automatically; sudo needs its explicit `-A` option. No blanket
password-prompt scraping or permission bypass is performed. The requesting
program and destination must still be trusted.

`gh` must be installed for GitHub sign-in. The CLI may save its resulting
credential in the Mac's normal credential store. A pending device code stays
only in the live inline request UI, never in saved chat history or push.

The paired API exposes `GET /api/v1/sessions/{id}/input` and
`POST /api/v1/sessions/{id}/input/{requestID}` with a `decision` and optional
`text`. Chat replies use `POST /api/v1/sessions/{id}/messages` with an explicit
`inputRequestID` and Auto delivery, retaining the existing image/video transport.
Only a still-pending question can accept that ID; stale replies fail instead of
starting or queuing another task. Capabilities, pending requests and counts are
advertised in tab snapshots. New phone clients can use text-only input replies
with older hosts; attached replies require `supportsChatInputReplies`.
Responses are never automatically retried after an uncertain connection;
reload the requests instead. Existing LAN/Tailscale routes work; no relay is
required. All native clients/host need the updated build.

## Background windows

While agents use Mac apps in [background windows](agent-windows.md), paired devices can watch each
one live, bring it to the front on the Mac, open its tab or stop it. The feature is off by default
and can only be turned on at the Mac.

## Mac attention, View Mac and Face ID

Open **Mac Permissions & View Mac** from the Remote tab menu, or **Mac permissions** in
Cantrip Agent's **Settings > About & Updates** (Cantrip Agent's View Mac is the display icon in
its header and opens full screen). The page reports Cantrip's Screen Recording,
Accessibility, Microphone and Speech Recognition grants, plus its own Keychain
access issues. Full Disk Access is labeled for manual review; there is no
blanket public permission-status API. Touch ID & Password shows local
authentication availability, not an approval request for another app.
Fixed **Open on Mac** actions open the appropriate system settings or Keychain
Access. They do not grant permissions or unlock secrets.
If the running app's files were replaced after launch, macOS cannot confirm
those grants; the host reports `restartRequired` (**Reopen Cantrip on the Mac**;
older Cantrip Agent builds show **Check on Mac**) instead of **Not granted**.
Quit and reopen Cantrip rather than re-granting.

When a supported Cantrip operation finds a missing permission or its own pairing
credential read is blocked, **Cantrip Mac needs attention** can be sent through
the existing opt-in input-alert subscription. No permission detail, dialog text
or credential goes to Apple. Repeated checks of the same unresolved issue do not
send repeated alerts. This is not a system-wide observer of other apps' dialogs.
If Cantrip cannot read its pairing credential at startup, Remote itself may be
unavailable and the issue needs local resolution; existing credentials are never
silently replaced.

To use View Mac:

1. On the host Mac, enable **Remote control daemon**, then **Allow paired clients
   to view and control this Mac** in Cantrip settings. It is off by default.
   Anyone holding the pairing token can request a session once this is enabled.
2. Grant Screen Recording on the Mac. Also grant Accessibility if you want
   pointer/keyboard control; view-only works without Accessibility.
3. On the remote client, explicitly start **View Mac** or enable control before
   starting. Cantrip Agent requires enrolled Face ID or Touch ID.
4. Choose a display, zoom and tap to click. Click the target field/window before
   sending text, Return/Tab/Escape/Delete/arrows or scroll commands. Text entry
   is masked locally but is typed into the Mac's actual focused field, which
   may not be a password field. Check focus before sending secrets.
5. In Cantrip Agent, View Mac opens full screen with a toolbar that drops down
   from the top. Tap to click, double-tap to double-click, tap with two fingers
   to right-click and drag with one finger to drag (e.g. a window by its title
   bar); pinch to zoom and move the zoomed screen with two fingers. Its keyboard
   button brings up the keyboard, which types each key straight onto the Mac.
   Drags are a `drag` input (`x`/`y` press, `toX`/`toY` release, fractions of
   the display); the Mac presses, moves in steps and releases, and leases say
   `supportsDrag: true` (older hosts leave it out).

This is a roughly one-frame-per-second assistance view, not full-rate screen
sharing or a replacement for all remote desktop features. Only one session is
allowed at a time. Each expires after five minutes, after 60 seconds without
activity, when disabled locally, or when Remote is stopped/re-paired. Leaving
the viewer or backgrounding the client clears its image/key and requests Stop;
if disconnected, the host timeout ends the lease. The Mac's panel and menu-bar
**End Remote View** action revoke it immediately.

Frames are captured in memory using ScreenCaptureKit, with per-session AES-GCM
encryption over the paired transport. Desktop commands are encrypted, sequence-
bound and tied to a recent frame/display layout. Repeated or stale commands
are rejected; ambiguous writes are not retried. No screenshots, typing or
clipboard contents are added to transcripts, journals, memory or model context
by this feature. The destination app still receives input and can store it.
The session key is delivered over the existing authenticated connection: a
third-party HTTPS-terminating proxy is in that trust path. This is not the
previously discussed end-to-end encrypted relay.

**Face ID/Touch ID is enforced by Cantrip Agent**, using a fresh biometric check
before an approval, action confirmation, password/passphrase submission or
starting a viewing/control lease. Ordinary chat question replies do not require
biometrics; the non-biometric response route accepts only question requests.
Authentication failure, cancellation, a changed Mac or an expired request never
proceeds. There is no silent device-passcode fallback; Deny and Cancel remain
available. The Mac/browser clients retain their paired-client authorization.
This does not provide device-attested biometric proof to the Mac or substitute
for a Mac Keychain access rule, macOS Touch ID, TCC grant or administrator login.

Protected dialogs may be blank in captures or reject injected input. Those
still require an allowed macOS authentication path or local interaction. View
Mac cannot grant its own initial capture/control permissions. Corporate
permissions remain subject to IT policy. Both native apps need updated builds.

## Cantrip Agent completion notifications

On iPhone/iPad, select a saved Mac and enable **Settings > Cantrip alerts >
Completion and input-needed alerts**. After a successful run and all queued
prompts finish, the Mac sends an Apple push notification with the tab name and
a short, Markdown-cleaned excerpt of the final answer. When the answer ends with
a section that begins on its own line with `Summary:`, the excerpt is that
section's first two lines instead. It does not ask another
model to summarize the conversation. Tap an alert to open that saved server and
tab. A removed/re-paired server is rejected; opening a notification never sends
a prompt. Private tabs, failures, Stop, redirects and intermediate automatic
recovery do not send success alerts.

Input requests also send **Cantrip needs your input**. These alerts contain no
question, command, password, device code or tab title. Tap to open the original
Mac/tab's conversation, with questions or secure-input buttons inline; tapping
never approves an action or opens an ordinary-question modal. A stale alert
cannot revive an answered or expired request. Attention alerts use the request's expiry, are
deduplicated, and unsent retries are removed when resolved. Already-delivered
Apple banners may remain. Older registration clients do not opt in to input
alerts until updated. Unsaved Private tabs and Private Local are excluded.

Agent questions and approvals never time out: they wait (and the run's inactivity
watchdog waits with them) until you answer, the agent withdraws them, or the turn
stops. Their `expiresAt` is 30 days out and only advertises that. Requests with a
hard outside limit keep it: a device-login code, Antigravity's 600 s hook, and the
fail-closed Privacy Gate and connector checks. When one of those runs out, the
asker is told the request is **unanswered** (`decision: "unanswered"`, which
clients can't send), never that you cancelled or dismissed it. A new or closed
prompt on the tab you have open reaches SSE clients as that tab's
`pendingInputCount` in `sessionsStatus`. When it differs from the prompts shown,
the iPhone, iPad, Mac Home window and browser clients fetch the tab at once, and
again after an SSE reconnect, instead of waiting for the 45 s heartbeat or a tab
switch.

Cantrip Home's background runs (scheduled tasks and incident investigations)
run in hidden sessions that are never tabs. Their input pushes read **Cantrip
Home needs your input** and open Cantrip Agent's Home Background list on that
run, where the approval or question is answered in place; Tasks marks the
waiting task with **Respond**. Browser Remote and Mac Remote show the same
requests in a **Cantrip Home needs your input** panel in the sticky header,
whichever tab is open, with **Approve once**, **Deny**, choices or a typed
answer. Answers go to the run's own session and the run continues.

The app icon's badge counts tabs with an alert nobody has looked at yet: a
finished run, or a question or approval still waiting. A tab counts once however
many alerts it sends, and a tab that finished while on screen in the Mac panel
doesn't count. Opening the tab anywhere (the Mac panel, Cantrip Agent, the Mac's
Home window) or answering its question lowers the count on every paired device
with a silent badge-only push; Cantrip Agent also clears that tab's alerts from
Notification Center. Clients report an open tab with
`POST /api/v1/sessions/<id>/seen`, which returns `{"badge": <count>}`; `GET
/api/v1/notifications` reports the same `badge`. **Cantrip Mac needs attention**
notices aren't a tab's and don't count. Alerts turned on before badges existed
add the **Badges** switch under iOS Settings > Notifications > Cantrip Agent
the next time the app opens.

This needs **updated native Cantrip Agent and Mac builds**, plus Apple Push
Notification service (APNs) configuration on the Mac. Foreground polling cannot
deliver alerts while iOS suspends the app. Enable the Push Notifications
capability for `com.itzhoang.hermbot` in the Apple Developer account and regenerate
its provisioning profiles before the next signed upload. Debug uses APNs
development; Release/TestFlight uses production.

Create an APNs signing key authorized for that bundle ID/environment in the
same Apple Developer team. Keep its `.p8` on the Mac, outside the repository,
and create `~/.config/Cantrip/apns.json`:

```json
{
  "keyID": "YOURKEYID1",
  "teamID": "YOURTEAM01",
  "privateKeyPath": "/absolute/private/path/AuthKey_YOURKEYID1.p8"
}
```

Restrict the key and configuration to the Mac user (file mode `600`). Use an
**APNs key**, not an App Store Connect API key. Configuration is reread without
restarting Cantrip. **Check notification setup** validates local configuration
and shows the latest provider error; it does not prove that Apple accepted the
key or displayed an alert. Actual signed-device delivery still needs an
end-to-end check after provisioning.

Registration/removal uses paired `GET/POST/DELETE /api/v1/notifications`.
Opt-in is per saved Mac and survives switching tabs/servers and locking the
phone. Turn it off while connected to that Mac before removing the server.
Subscriptions expire after 90 days without renewal; reopening the app renews
the selected Mac's registration. Rotating the Mac pairing token invalidates
old registrations. The Mac stores registrations and a bounded durable delivery
queue in `~/.cache/Cantrip/notifications/state.json` in a user-only directory.
Repeated completion callbacks are deduplicated; transient delivery failures
retry with backoff, and invalid Apple device tokens are removed. Alerts expire
after an hour. APNs acceptance is not proof of device delivery, and a lost
acknowledgement can still cause a repeated presentation despite collapse IDs.

In a [cluster](cluster.md#paired-devices) the main device also keeps where each
paired device's alerts go in the cluster's records, and passes the APNs key,
sealed, to the devices that can take over. After a takeover the new main device
sends the alerts and the others stay silent. A Mac's own `apns.json` counts
before the cluster's key.

The Mac must stay running with Remote enabled and internet access to Apple;
the phone needs connectivity for push and LAN/Tailscale access to open the
conversation. Focus, notification settings and OS scheduling affect presentation.
The tab title and preview travel through Apple and may appear on the Lock Screen.
No full transcript, pairing secret or APNs signing key goes to a relay service.

Cantrip Agent's Home Screen widget and Live Activity use the same APNs key and
`~/.config/Cantrip/apns.json` file. Paired phones register widget,
push-to-start and Live Activity update tokens with
`/api/v1/live-status/subscription`; the Mac then pushes tab-state refreshes
directly to APNs. Private and Private Local tabs are never included.
A tab waiting for an approval, answer, password or sign-in reports the first
request's title and `inputKind` (`approval`, `question`, `secret`, `login` or
`localAction`); the Live Activity puts that tab at the top and opens it on tap.
A new request in a waiting tab pushes immediately, like a state change. The
request's title (never an answer or secret) can appear on the Lock Screen.

## Send context during a task

Choose **Inject** in Cantrip Agent or Mac/browser Remote to add instructions
to a running local Copilot or Claude Code task without stopping it. **Auto**
also uses injection for messages classified as helpful same-task context.
The existing clients use the host's delivery path, so this behavior requires
the updated Mac host but no new phone API. **Queue**, **Redirect**, and **Stop**
keep their separate meanings.

The delivery status distinguishes pending submission, acceptance, and
uncertainty. Copilot consumes accepted steering at its next available model
request, not during an already committed tool call. Uncertain context sends
are not automatically replayed; the journal retains them for recovery.
Copilot Remote/ACP and unsupported backends continue to queue instead.

## Loading long conversations

Updated Cantrip Agent and Mac/browser Remote load recent messages first instead
of repeatedly downloading the entire live transcript. **Cantrip Agent and the native
Mac Remote tab start with the latest three prompt-and-reply exchanges**, including all
continuation or council replies belonging to each prompt. A new prompt counts
as the current exchange while its reply is still running.
Scroll up to load older exchanges automatically, all the way to the start of
the conversation, without losing your reading position. Loading starts about a
screen before the top, a small **Loading older messages…** row shows while a page
downloads, and short pages keep loading while less than a screen of history sits
above you. Only one page is requested at a time. There is no button to tap; a
**Retry** appears in that row only if a page fails, and automatic loading resumes
after it succeeds. Older history is not deleted, and expanded history stays open
while you browse or switch cached tabs.
Every loaded message includes its complete text. Tool steps come
complete by default; clients that add `steps=summary` (Cantrip Agent, the Mac's Home window
and the browser remote) get each step whose title, input and output together exceed
1 KB as a summary: its id, tool, state, a title of at most 512 bytes and
`detailBytes` (their full size) instead of its input and output. A busy tab's last
three turns can hold hundreds of steps (0.5–1 MB of commands and output, shown only
once a step is opened), which kept it from loading at all on a slow link. Opening
such a step loads it from `GET /api/v1/sessions/{id}/messages/{messageID}/steps/{stepID}`
(`{"step":{…}}`, complete). Small steps, short reasoning and long-prompt readers use
content already downloaded. Clients that don't ask (Windows, older apps) keep
receiving complete steps.
Reasoning is likewise sent as a summary to clients that add `reasoning=summary`
(Cantrip Agent, the Mac's Home window, the browser remote and Gateway for Windows): a reply
whose reasoning exceeds 2 KB carries only its step titles, an empty `thinking` and
`reasoningBytes` (the full size). One long-thinking reply could hold 350 KB of
reasoning (sent twice, as `thinking` and as steps), so opening its tab took 20
seconds on a slow link. The **Reasoning** section loads the text when opened from
`GET /api/v1/sessions/{id}/messages/{messageID}/reasoning` (`{"reasoning":[…],
"reasoningBytes":N}`); a reply still being written is read again each time it's
opened. Clients that don't ask keep receiving complete reasoning.
Older hosts that return previews retain the **Load full message and details** fallback.

A message whose turn didn't end normally carries `turnEnd` (`{"reason", "label"?, "code"?}`): why it
ended, as the backend stated it. `reason` is a value of `TurnEnd.Reason` (`usageLimit`, `refusal`,
`cancelled`, `timedOut`, `denied`, `crashed`, …), `label` is what every client shows and `code` is the
backend's own code. The message's `text` stays the backend's own words. A cause the backend didn't state is
`unknown`, without a label. A normal finish has no `turnEnd`; older clients ignore the field, and a
client that doesn't know a `reason` shows its `label`.

Automatic reads request `?history=recent`, including mutation acknowledgements.
The host targets 30 recent messages and a 192 KiB encoded message page (at least
one complete message), then extends the start back to the first response's user
prompt when available. A large response or multi-response turn may exceed these
soft limits so its prompt stays visible before its output; messages are never
truncated to fit. The same rules apply to requested older pages. This page budget
excludes metadata and the ordered queue.
Native Mac Remote and Cantrip Agent add `recentExchanges=3` to recent conversation
reads. Cantrip Agent also includes it on session mutations so their acknowledgements
do not collapse the transcript after a follow-up. The bounded opt-in (1-3) is
validated before any mutation and returns up to three complete exchanges within a
128 KiB encoded budget: older exchanges are left for scrolling up first, and the
newest exchange is always sent whole, whatever its size. A running prompt counts as
the newest exchange; older-page requests retain normal paging.
Browsers and clients without the opt-in keep their existing page sizes. Legacy hosts
without pagination retain the full transcript rather than hiding inaccessible history.
Page sizing and encoding run off the main actor and the lightweight tab-list queue.
Clients cache up to five tabs. Cantrip Agent and native Mac Remote keep three complete exchanges
until you expand history; other unattended clients target a rolling 120-message
window while retaining the boundary prompt and responses. Older-history loading
can expand these windows.

Session summaries advertise `supportsPagedHistory` and `historyRevision`.
Unchanged summaries need no detail download. A conditional detail read with
`revision=<historyRevision>` returns `{"unchanged":true}` if still current,
without constructing the message payload. `before=<first-message-UUID>` requests
the previous page; `hasOlderMessages` and `historyStartID` identify pagination
and conversation resets. A missing cursor returns 409, prompting a refresh.
Authenticated `GET /api/v1/sessions/{id}/messages/{messageID}` returns full
message details, using a separate host encoding queue.

Session snapshots advertise `supportsSSE` for non-private sessions. Clients can
open authenticated HTTP/1.1 chunked Server-Sent Events streams at
`GET /api/v1/sessions/{id}/events`, `GET /api/v1/home/events`, and
`GET /api/v1/home/familiar/events` (with optional `Last-Event-ID` replay) to
receive live `textDelta`, compact `thinkingSummary` (step title + byte count
without raw multi-KB reasoning text), `stepDelta`, `status`, and `turnComplete`
events plus periodic `: ping` keepalives (`Cache-Control: no-cache, no-store`,
`X-Accel-Buffering: no`) served on an isolated non-blocking broker queue.
Summary and tool events include an optional `timestamp` (Unix seconds). Clients
update the matching timeline entry by step number or tool ID, including when
answer text is unchanged. The last live event ID resumes the stream; it does
not advance the HTTP history cursor. On reconnect, a newer `latestSeq` or
changed history revision triggers a delta from the live reply even if a child
card is the last row. Missing replies trigger a coalesced recent-page refresh.
Clients automatically fall back to `?afterMessageID=<UUID>` incremental delta
polling if SSE disconnects, stalls, or targets an older host.

Catch-up on reconnect never replays a gapped sequence. A reconnect at most 128
`seq`s behind replays frame by frame, either all from the in-memory ring (when
it still holds every frame after `Last-Event-ID`) or all from the durable
SQLite rows (after a host restart), and only if that replay fits in half of the
stream's send queue. Anything else (further behind, frames no longer all
available, or too large) gets one `resync` event with no `id`, carrying
`latestSeq`, `reason` (`gap`, `truncated` or `budget`) and, while a reply is
still being written, `streamingMessageID`. iPhone, iPad, Familiar, the Mac Home
window and the web client then fetch one batched snapshot through the delta
endpoint (it includes the partial text of the reply in progress), hold live
`textDelta`s meanwhile, and merge them by offset once the snapshot is in, so
no text is dropped or repeated. They do the same when the app or browser tab
comes back after a minute or more. Cantrip Gateway for Windows polls and has
no SSE stream.

Tab-list polling remains single-flight: about 1.5 seconds between active/error refreshes,
5 seconds while idle, and paused while the client is inactive/hidden. A
successful tab-list read is applied immediately. A failed conversation read
keeps cached messages and reports a separate error, rather than treating a
reachable host as disconnected. On the HTTPS route, native clients fail a read only
when no data has arrived for a while, not because a slow transfer is still running:
small reads (the tab list) after 8 seconds without data (20 seconds in all);
conversation pages, Home's lists and full-message reads after 20 seconds without
data (5 minutes in all); changes after 12 seconds without data (2 minutes in all,
since a send's acknowledgement carries the tab's recent history). A fixed 20-second
cap used to discard a busy tab's history on a slow link before it finished, and the
next poll started over, so the tab never loaded. LAN read deadlines remain 2 seconds
for small reads and 20 seconds for conversations, and LAN connection establishment
still times out after 2 seconds. While a tab's conversation is on its way, Cantrip
Agent and the Mac's Home window show the tab's name with **Loading this tab…** (or the error
with **Retry**); polling retries a failed read on its own. Cantrip Agent history
downloads, chat images and the personal mascot do not hold its polling/mutation
gate, and tab polling continues during a slow download. Uncertain writes are never replayed.

Update both apps and reopen the host when active work has finished to enable
this behavior. Old clients retain the full-snapshot API, and new clients can
still read older hosts without pagination. Paging covers history currently
available in the live host session; it does not restore archived disk history.

## Liveness, readiness, and stall diagnostics

`GET /health` returns the pre-encoded `{"protocol":1,"status":"ok"}` response on the host's
network queue, without waiting for MainActor or transcript JSON encoding.
It requires no HTTP bearer token (the native LAN transport still requires its
TLS pairing key). This is **liveness only**, not proof that sessions are usable.
`protocol` is the [cluster](cluster.md) protocol version; a host in a cluster also
reports `clusterId`, `memberRevision` and `leader`. Clients read `status` only.

Pairing-authenticated `GET /api/v1/ready` exercises the same MainActor session
snapshots and JSON queue as `GET /api/v1/sessions`. It returns `status: "ready"`
and the non-private session summaries, or 503 if the session manager is absent.
It is a read-only snapshot check, not a backend/provider or disk-durability
check. A blocked session handler/encoder delays readiness even when health is
fast. Both native clients continue to use authenticated session reads for
route recovery; neither promotes a connection based on `/health`.

The Mac log's `remote-request:` entries contain generated request IDs,
allowlisted route/method labels, status, response bytes, outcome, and monotonic
millisecond timings for receiving/parsing, MainActor wait, handler work,
snapshots, journal wait, JSON queue wait/encoding, compression and response sending.
`bytes` is the response body as encoded and `wire_bytes` what was actually sent
after compression. Home's endpoints log as `home`, `home_tasks`,
`home_artifacts`, `home_views` and `home_other`, and the personal mascot as
`mascot`; a `304` logs zero bytes.
Responses include `X-Cantrip-Request-ID` for correlation. These entries contain
no pairing tokens, session IDs, raw paths, request/response bodies, or chat text.
Other existing app log categories may contain sensitive information; do not
share the entire log unredacted.

### Data use while a client is open

Clients poll the Mac: every 1.5 seconds while the tab on screen (or Home) is
working, and every 5 seconds otherwise, so status for other tabs updates within
5 seconds. The Mac's Home window polls every 15 seconds while another app is
frontmost and catches up as soon as it's brought forward. The browser remote
pauses while its page is hidden, and Cantrip Agent stops in the background.

Responses of 4 KB or more are gzip-compressed (typically 3–4× smaller) for
clients that send `Accept-Encoding: gzip`. Browsers and the Tailscale route
ask for it automatically; the native local-network route asks for it with
current Cantrip Agent, the Mac's Home window and Mac Remote builds. Older
clients keep receiving uncompressed responses.

`GET /api/v1/home/tasks`, `GET /api/v1/home/artifacts`, `GET /api/v1/home/upcoming`,
`GET /api/v1/home/calendar` (see [Calendar](cantrip-home.md#calendar)),
`GET /api/v1/home/goals`, `GET /api/v1/home/decisions`, `GET /api/v1/home/leases`, and `GET /api/v1/hooks`
(see [Upcoming](cantrip-home.md#upcoming) and [Goals, Circuit Breakers, and Resource Leases](cantrip-home.md#goals-circuit-breakers-and-resource-leases)) accept `?revision=<revision>` from their last response. While nothing has changed
they reply `{"unchanged":true,"revision":"…"}` instead of the full list (about
640 KB for a large tracker workspace), as tab reads already do. A storage
error always returns the full list with its error.

A task's latest-run forecast stays live (see
[Cantrip Home](cantrip-home.md)), so the tasks list used to change, with a new
revision and tag, every time the Mac rebuilt one. Clients that send
`GET /api/v1/home/tasks?liveCards=separate` (also on `POST …/tasks/<id>/move`)
get those cards as stored, marked `"live":true`, and a `revision` that moves
only when the list itself does, so an unchanged list keeps answering
`unchanged` or 304. They read the current versions from
`GET /api/v1/home/live-cards[?revision=]`:
`{"revision","staleAfter":900,"liveWindow":86400,"cards":[{"taskID","runID","card"}]}`,
where each card keeps its stored `id`. Reading it also starts rebuilds for
stale cards. A client shows a live card's current version and marks it
"Updating…" while it's older than `staleAfter` (or not read yet) and its run
finished less than `liveWindow` seconds ago, so an old forecast never reads as
current. Clients that don't ask get the current cards in the list and a
revision that includes the live cards'. Cantrip Agent, the Mac's Home window, the web
page and Gateway for Windows ask.

Successful JSON reads (`GET`) also carry a weak `ETag` of the response body
(before compression). A client that sends it back as `If-None-Match` gets
`304 Not Modified` with no body while the response is unchanged. Responses stay `Cache-Control: no-store`, so browsers
keep nothing; only clients that keep their own copy send the header, and others
always get the full response. Cantrip.app's Home window keeps
the latest answers in memory and revalidate them (on the Tailscale route; the
local network skips it). The web page and Gateway for Windows keep up to 16
tagged reads in memory and send their tags on the next read of the same URL.
Mac Remote's bridge doesn't forward the header, so it always gets full answers. Cantrip Agent on iPhone and iPad keeps the last
tab list, Home chat, the tabs last open, Tasks, artifacts and views per paired
Mac (in its Caches, protected while the device is locked), draws them at once on
a cold launch marked "Saved copy · Updating…" until the Mac confirms or replaces
each, and sends their tags back. Removing or unpairing the Mac deletes its copy.

Requests still pending after one second log their current stage, then every
five seconds. Response writes have a 15-second deadline and log numeric network
errors or `send_timeout` before closing the socket. `sent` means Network.framework
processed the bytes, not that the remote client received or displayed them.
This does not change client read budgets or make timed-out mutations safe to
replay. A mutation's successful response waits for its pending journal writes;
a storage failure returns an explicit HTTP 500 warning that the action may
already have applied.

For another stall, compare timestamp-aligned host loopback and HTTPS health
**and readiness**, alongside client HTTPS and authenticated TLS-PSK LAN session
reads. Fast health with slow readiness identifies session-path contention;
fast host loopback with slow HTTPS points beyond that handler. Host-only probes
cannot establish what happened on the remote client's tunnel/network path.
These changes require updating and reopening the Mac host, not a Cantrip Agent
release. Packaging with `make app` alone does not interrupt or update the running
process; it stages the build for the next launch.

**You need:** a Mac with Cantrip running, an available backend on that Mac,
and access to its Settings. Native clients on the same local network do not
need Tailscale. Save a Tailscale URL for preferred access both at home and away.

## 1. Enable the host Mac

1. On the Mac that will do the work, open Cantrip with **Option+Space**.
2. Open the **gear** (Settings › **Macs**) and enable **Remote control**.
3. Leave **HTTP port** at `8765` unless you have a reason to change it. This is
   the loopback port used for the optional Tailscale proxy, not a LAN web URL.
4. Click **Show Pairing Code** and scan it with the iPhone camera, or copy its
   link and open it privately on your client (`cantrip pair` in Terminal shows
   the same).
5. Keep the host awake and signed in. Enable **About & Updates › Open at
   login** if desired.

**Expected result:** no Remote error is shown in Settings. Native clients
can discover the host and authenticate using the token.

No one at the Mac, or reaching it over SSH or remote desktop? Run it without
windows and pair from Terminal instead: see [Headless host](headless.md).

The token authorizes access to non-private sessions and their controls, plus
read-only access to saved Cantrip memory.
Do not put it in a screenshot, shared note, issue, URL, or source repository.
Remote prompts use the host's configured backend and action permissions.

## 2a. Connect Cantrip Agent on iPhone or iPad

**Before you start:** install a current Cantrip Agent build (iOS/iPadOS 26+).
Cantrip Agent is a separate app; installing Cantrip does not install it.
See [Cantrip Agent's README](../Clients/CantripIOS/README.md) for its
installation information.

1. Put the phone/tablet and host Mac on the same local network.
2. In Cantrip Agent, open **Settings** using the **gear**.
3. In **Cantrip Remote**, paste the **Pairing token**.
4. Leave **Tailscale URL (optional, preferred when saved)** blank for LAN-only use.
5. Tap **Save and Connect**. Allow Local Network access if prompted.
6. Return to chat. Open the backend/execution picker (shown as `</>` for the
   coding choice), then choose **Cantrip Remote**.
7. Select an existing session or use the **+** control to create one.
8. Send `Reply with a short message to confirm this remote connection.`

**Expected result:** the client reports a connection and shows the host
session's live output. The work runs on the Mac, not on the iPhone/iPad.

### See queued prompts in Cantrip Agent

**Auto** is the default for typed and voice sends. The host Mac interprets
busy-run messages using the same [routing policy](sessions-and-council.md#how-auto-decides)
as local sends; the phone does not launch another agent. A status line explains
whether the message was queued, injected, or redirected. The delivery menu
keeps one-message Queue/Redirect/Inject overrides.

Auto requires an updated, relaunched Mac host (`supportsAutoDelivery` in
authenticated session snapshots). Cantrip Agent leaves your draft unsent and
shows an update notice on older hosts; manual modes still work. API messages
accept `mode: "auto"`; omitted mode also defaults to Auto.

While a response is running, choose **Queue** to always wait for current work.
The **Queued messages** card above the iOS composer shows the count and next
prompt. Tap it for the full pending prompts in execution order, including
those queued from the Mac or another device. A prompt leaves the queue when
it starts or is delivered into the current task. Messages being classified
are already accepted and appear in this queue until delivery is decided.

Both apps must be current: the Mac's authenticated session detail includes
the ordered queue IDs and text. Older hosts provide only a count; Cantrip Agent
shows an update notice rather than an empty queue. Update and relaunch Cantrip
on the host to enable queue contents. Disconnected clients show the last
known queue until they reconnect.

Tap a queued prompt's **trash button**, or swipe left and tap **Remove**, to
remove it without stopping the active task. This requires the host's
`supportsQueueRemoval` capability. Cantrip Agent disables removal while
disconnected or a mutation is pending and waits for the authoritative snapshot.
The authenticated `DELETE /api/v1/sessions/{sessionID}/queue/{promptID}` endpoint
uses the stable prompt ID and the same durable removal as the Mac UI. A prompt
that has already started or been removed returns HTTP 409; no other prompt or
running task is affected.

Tap **Send now** on a queued prompt (or swipe right on it) to stop waiting for
the current work. On the Mac, use the arrow button on the queued row. An idle tab
starts the prompt at once. A local Copilot or Claude Code task takes it as a live
message. Copilot also moves the step it was blocked on (a long command or
synchronous agent) to the background. Background watchers and other agents keep
running, and their results still arrive in the same chat. A Copilot task waiting on
`read_agent` reads the message when that wait returns. Commands (`!`, `/`), councils
and backends without live input redirect instead, which stops the current task. A
pending question must be answered first. This requires the host's
`supportsQueueSendNow` capability. The authenticated
`POST /api/v1/sessions/{sessionID}/queue/{promptID}/send` endpoint takes an empty
body (`{}`) and returns the updated session. A prompt that has already left the
queue, or one that can't be sent yet, returns HTTP 409 with the reason. A message
that can't be sent yet because the task is starting, saving or about to continue
after an interruption moves to the front of the queue.

### Browse saved memory in Cantrip Agent

Open **hamburger menu > Cantrip Memory** to see core facts/conventions,
preferences, saved procedure notes, and daily session logs on the connected
Mac. Filenames, sizes, and modification times appear in categorized sections.
Search finds matching filenames throughout the memory folder. Opening a core
file also shows its character cap and usage when the whole file fits on a page.

Update Cantrip Agent and reopen an updated Cantrip host first. The viewer uses
existing paired LAN/Tailscale access and never edits or creates memory files,
records retrieval usage, or invokes an agent. Disabling memory for conversations
does not prevent viewing previously saved files.

Authenticated `GET /api/v1/memory?q=<filename-search>&after=<cursor>` returns
`enabled`, `exists`, up to 50 `documents`, and an optional `nextCursor`.
Entries contain `id`, `category`, byte size, modification time (Unix seconds),
and an optional core `characterLimit`. `GET /api/v1/memory/document?id=<id>`
returns the selected file's metadata, saved text, `offset`, `nextOffset`, and
`revision`. Subsequent reads supply `offset` and the same `revision`; a changed
file returns 409 so the reader can reload instead of mixing versions.
File pages are at most 16 KiB and preserve UTF-8 boundaries.

Only regular, non-hidden `.md` files directly in the configured memory folder
or its `sessions` directory are exposed. Symlinked entries and hard links
are excluded, and client paths cannot escape that scope. All writes return
405. Disk reads use a separate utility queue; mobile requests use the 20-second
content deadline without holding the chat polling/mutation gate. No file text
is prefetched or persisted as a mobile offline copy. Server changes reset the
viewer, and old hosts show an update notice rather than an empty memory list.

### Dictation vocabulary for Cantrip Agent

Cantrip Agent asks the connected Mac for names that dictation should spell
your way: project tab names, companies, and the people you contact most. The
host needs this API (older hosts return 404).

Authenticated `GET /api/v1/voice/vocabulary` uses the same pairing token and
routes as the memory viewer (Tailscale HTTPS and the encrypted LAN listener):

```json
{
  "version": 1,
  "generatedAt": 1798000000.0,
  "terms": [{"text": "Orbitly", "kind": "project", "weight": 0.9, "sources": ["tabs", "memory"], "aliases": []}],
  "people": [{"name": "Marisol Quintero", "handles": ["+15550102030", "marisol@example.com"], "count": 12, "sources": ["messages", "calls"]}],
  "unavailable": ["messages: Cantrip can't read Messages (Full Disk Access is off)"]
}
```

| Source | What is read | Result |
|---|---|---|
| `tabs` | Custom names of open tabs, excluding private tabs, Private Local and Cantrip Home | `project` terms (0.9) |
| `memory` | The first `# ` heading in the first 4 KB of each top-level note, excluding `MEMORY.md`, `USER.md` and `sessions/`. The file name is used if the heading has no names. | `note` terms (0.7) |
| `home` | Names in Cantrip Home task titles, company/contact/vendor/venue-style text fields in task lists, and names NLTagger finds in those lists' text (at most 200 records) | `task` (0.6), `company`/`person` (0.8; 0.5 or 0.4 when found in text) |
| `messages` | Messages per phone number or email address in the last 60 days | `people` |
| `calls` | Calls per number or address in the last 60 days, with the saved caller name | `people` |
| `calendar` | Attendee and organizer names from 30 days ago to 14 days ahead | `person` terms (0.6) and `people` |
| `contacts` | Names for phone numbers and email addresses found in messages and calls | `people[].name` |

Named people also become `person` terms weighted from 0.85 (most frequent) to 0.5.
Terms are deduplicated without regard to case. The spelling with inner capitals,
such as "QuillKit", is kept. Terms are sorted by weight, limited to 300, and
accented terms get an unaccented alias. Entries in `people` merge when they share a
handle or a name. The list is limited to 100 people with up to 4 handles each.
Emails are lowercase. Phone numbers are `+` followed by digits, and 10-digit
numbers get +1. Short codes are omitted.

Cantrip opens every source read-only and writes nothing. It never asks for a
permission for this endpoint. Messages and call history need Full Disk Access.
Calendar needs full Calendar access, and names need Contacts access. Cantrip must
already have these permissions. If a source is
unavailable, fails, or takes more than 2 seconds, Cantrip skips it and adds a
`source: reason` entry to `unavailable`. The rest of the response is
still returned. The response is computed off the main thread and kept in
memory for 10 minutes. `Cantrip.log` records only counts and timings
(`voice-vocabulary:` lines).

### Voice turns with Cantrip Home

A voice client (Cantrip on Apple Watch) sends a short clip, and the Mac does the
rest. It transcribes the clip with Apple's on-device recognizer, using the
vocabulary above as hints. It sends the words to Cantrip Home's chat like a typed
message (queued, so they never steer the task already running) and follows that
message's reply. Every client sees the exchange in Home. These endpoints accept
the pairing token, or a registered watch's signature (see Apple Watch below).

- `POST /api/v1/voice/turns` with `Content-Type: audio/mp4` (AAC) or `audio/wav`
  (up to 4 MB; optional `X-Cantrip-Location` header with base64-encoded JSON
  location), or JSON `{"text": "…", "location"?: {…}}`, answers `202 {"turn": …}`.
  A clip with no speech gets `422`, a malformed location gets `400`, and Home
  being off gets `503`.
- `GET /api/v1/voice/turns/<id>?wait=<0–25>` waits up to that many seconds for
  the turn to change, then answers `{"turn": …}`.
- `GET /api/v1/voice/config` answers `{"home": {"available": true}, "internet": null}`.

```json
{"turn": {"id": "…", "status": "done", "transcript": "what's on my calendar",
  "reply": "You have **two** meetings…", "spoken": "You have two meetings…",
  "createdAt": "2026-11-01T19:00:00Z"}}
```

`status` is `queued`, `thinking`, `done` or `failed` (with `error`). `spoken` is
the reply as plain sentences: code and tables are mentioned rather than read,
links become their words, and a long answer stops after about 1,200 characters
with "The rest is on screen." Turns are kept in memory for an hour.

### Apple Watch

Cantrip on Apple Watch talks to Home through the voice API above without the
pairing token. When you set it up, the watch makes a signing key in its Secure
Enclave, which never leaves the watch. Cantrip Agent on the paired iPhone then
registers the public key with `POST /api/v1/watch/devices`
(`{"name": "Apple Watch", "publicKey": "<base64 X9.63 P-256 key>"}`, pairing token
required). It answers `201 {"device": {"id", "name", "addedAt", "lastUsedAt"}}`,
or `200` when that key is already registered. `GET /api/v1/watch/devices` lists
the watches, and `DELETE /api/v1/watch/devices/<id>` removes one at once. The list
is `~/.cache/Cantrip/watch-devices.json` (mode 600, public keys only), up to 10
watches.

Each watch request carries `X-Cantrip-Device` (its ID), `X-Cantrip-Time` (Unix
seconds), `X-Cantrip-Nonce` (at least 16 random bytes, base64url) and
`X-Cantrip-Signature`: base64 of the ECDSA P-256 SHA-256 signature (DER) over
these lines, joined by newlines:

```text
cantrip-device-v1
POST
/api/v1/voice/turns
1793580000
<nonce>
<lowercase hex SHA-256 of the body>
```

The second and third lines are the method and the request target exactly as
sent, query included. Cantrip refuses a removed or unknown watch, a time more
than 5 minutes from the Mac's, a nonce that watch already used in the last 10
minutes, and a bad signature, all with `401`. A watch's signature opens only
the explicit voice & interactive Watch Surface routes:

- `GET /api/v1/voice/config` (includes `home`, `internet`, `surfaces`, live `tabs` counts, and `duplex` summary)
- `POST /api/v1/voice/turns` and `GET /api/v1/voice/turns/<id>` (responses carry
  optional `surfaces` for live approvals, verified weather/places/cards, and
  agent-composed Watch Surfaces)
- `GET /api/v1/voice/duplex` (WebSocket), `GET /api/v1/voice/duplex/status`, and
  `POST /api/v1/voice/duplex/telemetry` (streams `watch.surface`, `watch.surface.state`,
  and `watch.surface.remove` events live alongside audio and records Watch duplex
  diagnostic telemetry in `Cantrip.log`)
- `GET /api/v1/voice/surfaces` (active and recently resolved Watch Surfaces plus live tab counts)
- `POST /api/v1/voice/inputs/<id>` (approve/deny non-secret approvals or submit
  `ask_user` choices; `.secret` password prompts return `403`, and already
  resolved/expired prompts return `409`)
- `POST /api/v1/voice/surfaces/<id>/action` (invoke host-declared interactive
  toggles, checklists, steppers, choices, or follow-up action buttons)
- `POST /api/v1/watch/location` (lightweight throttled GPS update from a Watch
  with **Share location** enabled, used to update optional local Home Assistant
  `device_tracker.see` forwarding)

Every other endpoint — including `/api/v1/voice/duplex/config`,
`/api/v1/voice/vocabulary`, `/api/v1/watch/devices`, `/api/v1/policy`, and all
session/admin routes — remains off-limits to Watch signatures and returns `404`
on the `:8799` Funnel listener.

**Settings › Remote control › Apple Watch** (shown while Cantrip Home is on) lists
the watches, with when each was last used and a Remove button. Normally a watch
reaches the Mac at the iPhone's Tailscale address, which works while it uses the
paired iPhone's connection. **Reach Home from the watch over the internet** (off
by default) adds a route for a watch on its own Wi-Fi or cellular:

- Cantrip listens on `127.0.0.1:8799` for the voice API only. It answers only
  signed requests from registered watches; the pairing token, `/health` and
  every other path get `401` or `404`.
- Switching it on runs `tailscale funnel --bg --yes --https=10000
  http://127.0.0.1:8799`, which replaces anything else served on port 10000.
  Switching it off runs `tailscale funnel --yes --https=10000 off`. Funnel must be
  allowed for the Mac in the tailnet policy; if it isn't, Settings says so.
- `GET /api/v1/voice/config` and the watch list then report
  `"internet": "https://<mac>.<tailnet>.ts.net:10000"`, so watches pick it up.
- At launch Cantrip restarts the listener and puts the Funnel back only if it's
  missing. Turning Remote control off stops the listener but leaves Tailscale's
  config alone.

### Tab mentions

Session snapshots carry two flags for `@` mentions
([Mention a tab](sessions-and-council.md#mention-a-tab)):

- `supportsTabMentions` on the session you're writing in: `true` for normal
  tabs and Cantrip Home (the `home` snapshot), `false` for Private Local and
  Home's background sessions. Clients show no mention list without it (older
  hosts don't send it).
- `mentionable` on each listed session: whether a composer may suggest it.
  Private Local and Home are `false`; private tabs aren't listed at all.

Clients send a picked mention inside the message `text` of the usual send
request as `@[Label](cantrip-tab:<tab UUID>)` (Label is the tab title on one
line, without `[` or `]`, at most 60 characters). The Mac checks every ID and
tells the model which tab it means; an ID that isn't mentionable is reported
as unavailable. User messages keep the token, so clients render it as
*@Label*; queued items' `displayText`, thread quotes and tab previews already
read *@Label*.

### Slash command suggestions

Session snapshots (normal tabs and Cantrip Home) include
`"supportsBackendCommands": true`. Clients then call authenticated
`GET /api/v1/sessions/{id}/commands` (add `?refresh=true` to rediscover) when
the composer text starts with `/`:

```json
{
  "backend": "Copilot",
  "workdir": "/Users/me/project",
  "revision": "5b1c0e2a9f3d",
  "status": null,
  "commands": [
    {"name": "plan", "description": "Create an implementation plan before coding", "kind": "builtin",
     "source": "Copilot", "inputHint": "prompt", "requiresInput": false, "aliases": [],
     "insert": "/plan ", "availability": "runs", "note": null, "action": null}
  ]
}
```

`kind` is `builtin`, `custom`, `skill` or `cantrip` (a script in
`~/.config/cantrip/commands`). `availability` is `runs`, `cantrip` (handled by
Cantrip, for example `"action": "modelSettings"`) or `unavailable` (`note`
says why). Put `insert` into the composer exactly; Codex skills insert `$name`.
`status` explains an empty or partial list, for example a backend that isn't
installed or signed in. The first request for a folder can take a few seconds
(at most 8; then `status` asks to try again); later ones are served from the
Mac's cache. Clients send the chosen command as ordinary message text. See
[Extensions and skills](extensions-and-skills.md#use-your-agents-own-slash-commands-and-skills)
for what each backend lists and which commands are dimmed.

### Update and rebuild this Mac from Cantrip Agent

Use **Settings > Cantrip Mac > Update & Rebuild Cantrip** in an updated
Cantrip Agent. The host needs this API installed and reopened once first.
The app must run as `Cantrip.app` beside its source checkout's `.git` and
`Makefile`; existing Git authentication, Xcode, and signing configuration
remain on the Mac.

**Check for Updates** fetches `origin/main` and reports the branch, local edits,
and newer commit count. **Update & Rebuild** requires clean `main`, uses a
fast-forward-only merge, and runs `make app`. **Rebuild Current Source** skips
pulling and includes local edits, but refuses unresolved merge conflicts.
No action stashes, resets, rebases, or discards work. Build output is limited
to its latest 16,000 characters; errors remain visible.

Building leaves the current app and its files untouched: the signed build is
staged beside it as `.Cantrip.app.pending`, so the running app keeps valid
macOS permissions. Status reports that staged build as `installedBuild`.
**Restart Cantrip** is separate and explicitly confirmed, verifies the staged
(or installed) signature, flushes session journals, rechecks for active work,
then quits cleanly and reopens that exact bundle path. The launch installs the
staged build before starting. Builds and restart refuse busy tabs, queues, persistent shell
commands (including private sessions) and Cantrip Home's queued or running tasks, since a task
cut off mid-run isn't retried; they never cancel a run. New work that
starts during a build is left alone and blocks a subsequent restart.

Pairing-authenticated `GET /api/v1/maintenance` returns build identities,
availability, an opaque `revision`, `busySessions` (busy tabs plus Home's queued and running
tasks), latest operation,
and accepted request IDs. `POST` accepts exactly `id` (UUID), `revision` (from
the latest status), and `action` (`check`, `update`, `rebuild`, `restart`);
it returns 202 while the Mac continues independently of the phone. It accepts
no client-specified shell commands, repository paths, or branches.

The status also says how Cantrip was installed: `install` is `source` (a
checkout) or `release` (a release's disk image), and `actions` lists what the
Mac accepts. A release install has no `rebuild`; `check` reads GitHub's latest
release (`latestVersion`), and `update` downloads its disk image, verifies the
checksum and the app's Developer ID signature and notarization, and stages it
for the next launch without waiting for idle tabs. Restart installs it.

The latest job and 64 request receipts persist in user-only
`~/.cache/Cantrip/maintenance/state.json`. Retrying an accepted ID does not
rerun it; reusing an ID for a different request fails. Every accepted operation
rotates the revision, so even an old retry whose receipt was evicted cannot
start work again. A lost mobile acknowledgement retains the same pending
request per saved Mac; polling reconciles it without repeating the mutation.
Only foreground status polling pauses when iOS backgrounds.

If the Mac app exits during a build, the next host reports it interrupted,
not successful; inspect the checkout before retrying. Restart errors are
logged to `~/Library/Logs/Cantrip-restart.log`. This updates only the selected
Mac, not other hosts or the iPhone app.

### See usage limits in Cantrip Agent

Tap the **usage gauge beside the Local/Remote lane picker (antenna)** in
Cantrip Agent's top header. It leads with the limit your Mac's backend uses:
on Claude Code, Antigravity or Codex, that backend's window closest to its limit (for
example `Week 32%`); on Copilot, **AI credits used / total**. **Usage Limits**
shows them all: Claude Code's 5-hour session and weekly limits (and per-model
weekly limits when the plan has them), Antigravity's weekly and 5-hour limits
for each model group (Gemini, Claude and GPT, Gemini 4 Argon), Codex's 5-hour
and weekly limits (one 30-day limit on the free plan, and any model's own),
each with its reset time, then the Copilot allowance with its reset time, additional usage
and account. It is available from every
chat lane; it does not switch sessions or change which backend receives your
messages. Cantrip Gateway (Mac and Windows) has the same sheet.

The Mac reads the limits the way the providers' own tools do, in well under a
second: Claude's usage API with Claude Code's sign-in from the login keychain
(read only, never refreshed, so Claude Code's own sign-in is untouched), and
GitHub's Copilot allowance endpoint with the `gh` sign-in, and Antigravity's
own `agy -p /usage` (answered by the CLI without a model call, so checking
spends no quota), and Codex's `account/rateLimits/read` from `codex app-server`
(also no model call; a running Codex tab updates it as it works). When `gh` isn't
signed in, it falls back to the Copilot SDK reader (Node.js and a recent
Copilot CLI). It refreshes every five minutes on its own, and a Claude window
at 100%, or a used-up Antigravity window in the group the Mac's Antigravity
model runs on (Gemini for Auto), sends new messages to the usage limit fallback
right away.

Pairing-authenticated, read-only `GET /api/v1/copilot/usage` returns a cached
snapshot immediately and starts a background lookup at most once a minute:
Copilot's allowance at the top level, Claude Code's limits under `claude`
(`account.windows[]`: `id`, `percentUsed`, `resetsAt`, `severity`,
`lockedReason`; `checkedAt`, `error`), Antigravity's under `antigravity`
(`account.groups[]`: `name`, `models`, `buckets[]` with `id`, `name`,
`window`, `remainingPercent`, `resetsAt`; `checkedAt`, `error`),
`activeBackend`, and the [OpenAI-compatible API](backends.md#serve-your-backends-to-other-apps-openai-compatible-api)'s
calls under `endpoint` (`enabled`, `listening`, `port`, `consumers[]`: `name`,
`lastCallAt`, and `today`/`week` totals with `calls`, `failed`, `limited`,
`inputTokens`, `outputTokens`, `premiumRequests`, `costUSD` and calls per
backend in `backends`; absent on older hosts). Mac and mobile
share that cache. Only these fields leave the Mac, never tokens or
authentication payloads. The phone polls while foregrounded; pull-to-refresh
does not bypass the host throttle. Re-pairing clears the phone's old snapshot.

Credit/token amounts use the reported credit units directly, not prompt counts.
Missing amounts remain unavailable, not inferred from rounded percentages.
Legacy plans retain request labels and unlimited allowances remain unlimited.
Resets come from the raw account's
UTC reset date, not the SDK's synthesized snapshot-time fallback. Unknown
resets stay unknown. Failed refreshes retain explicitly stale readings;
snapshots also become stale after five minutes without retrieval, ten minutes
of source age, or a passed reset. Older hosts show an update notice. This is
not a live model-specific or short-term rate-limit meter.

### See GitHub builds in Cantrip Agent

Open the mobile **hamburger menu > GitHub Builds** from any chat lane.
This read-only dashboard separates running jobs, queued/eligible jobs, and
workflow waits across configured app repositories. It shows the app, workflow
run number/attempt, job, current step, branch/commit, elapsed time, runner
online/busy state, and a link to GitHub.

Update and reopen **both apps** first. On the Cantrip Mac, install GitHub CLI
and sign in with `gh auth login`. The login needs access to each repository's
Actions and runner list (for a fine-grained token, **Actions: read** and
**Administration: read**). GitHub credentials remain on the Mac; the mobile
client uses its existing Cantrip pairing token.

Create `~/.config/Cantrip/github-builds.json` on the host with an explicit
list of repository-scoped runner registrations, using exact runner names:

```json
[
  {"repository": "your-account/ios-app", "app": "My iOS App", "runner": "ios-mac"},
  {"repository": "your-account/reader", "app": "Reader", "runner": "reader-mac"}
]
```

Each repository appears once; up to 20 entries are supported. Different
registrations can share one physical Mac. This dashboard does not serialize,
start, cancel, or change builds. Edits to the configuration are read at the
next GitHub refresh; do not put tokens in this file.

Authenticated `GET /api/v1/github/builds` returns an immediate cached snapshot
and triggers a background refresh at most once per minute while polled.
The client polls only while the screen is visible and foregrounded. Refresh
and pull-to-refresh read that cache without bypassing the host's rate limit.
Runners are matched by assigned ID or by **all** requested labels for
unassigned jobs; jobs assigned to other runners and GitHub-hosted jobs with
nonmatching labels are excluded. Workflows whose jobs/labels aren't available
yet are shown separately with unknown runner eligibility.

Waiting work is sorted by workflow creation time, **not a guaranteed FIFO
queue**. Approval, dependencies, concurrency rules, and other eligible runners
can change when or where it starts. Completed jobs disappear on refresh.
The current run attempt is used after retries. Per-repository failures retain
the last snapshot with an explicit warning and timestamp; missing setup,
authentication failures, or incomplete/pagination-limited results never
masquerade as an empty queue. Data older than two minutes is marked stale.
Scans are bounded to 1,000 results per list, 100 active workflows and 500
displayed jobs per repository; exceeding a bound surfaces an explicit warning.
GitHub has its own reporting lag, so a busy runner can temporarily have no
matching running job in its latest API response.

## 2b. Connect from another Mac

1. Install and open Cantrip on the second Mac.
2. Put both Macs on the same local network.
3. Select the second Mac's **Remote** tab, or press **Command+1**.
4. Paste the host's **Pairing token**.
5. Leave the optional HTTPS address blank for LAN-only use.
6. Click **Connect** and allow Local Network access if prompted.
7. Select or create a session in the remote view, then send a short question.

**Expected result:** the connection header shows **Local network** and the
Remote tab's status indicator becomes green while the host responds.
Remote sessions stay inside this view; they do not become local tabs on the
second Mac.

Remote sessions appear in an **expanded Tabs list on the left**, with **+**
for a new tab and per-row close/name/lock controls. Scroll vertically with a
trackpad, mouse wheel, or scrollbar to reach every tab. The list scrolls
independently of the conversation, keeps its place during background refreshes,
and brings selected or newly created tabs into view.

Each Mac Remote tab shows a pulsing brain while working, the host's current
activity, and any queued-message count. The selected tab's status also stays
visible near the message box while you scroll through older output. Idle tabs
show **Ready**, and interrupted tabs that can resume show **Paused**. Expand
the existing tool steps in the conversation for inputs, outputs, and results.
These are live activity indicators, not estimated completion percentages.
During a disconnect, activity animations stop and status is marked **Last
known** until the connection recovers. Reduce Motion disables the animations.

The main Cantrip session tabs stay **across the top**. Ordinary browser clients
also keep their horizontal tab strip with trackpad/mouse-wheel scrolling.
Update and reopen the host, then reload the Mac Remote view to get the sidebar
and progress indicators; no Cantrip Agent update is needed.

Use **Change server** to configure a different host.

## 2c. Connect from (or host on) a Windows PC

[Cantrip for Windows](../Clients/CantripGatewayMac/windows/) unifies full local
Windows hosting (sessions, CLI backends, terminal, Home, Autonomy, Hooks, Memory,
and remote pairing over encrypted LAN TLS-PSK or Tailscale HTTPS) with remote
client access to paired Macs or other Windows PCs. On another host, run
`cantrip pair --direct` and paste the printed link into **Settings → Connection**,
or enable **Allow remote connections** under **Settings → Host & Pairing** on
your Windows PC to pair iPhone, macOS, or another PC with it.
**Settings > Remote control** and the pairing token. The Windows app doesn't use
Bonjour, so set a fixed **Encrypted LAN port** if you don't want to re-enter it
after Cantrip restarts.

The LAN listener accepts two pre-shared-key suites with the same identity and key:
the original one Apple clients use, and ECDHE-PSK with ChaCha20-Poly1305 for
clients built on BoringSSL, such as Electron. Apple clients are unchanged. The
Windows app needs Cantrip v1.0-161 or later on the Mac.

## Artifacts in the browser Remote

When Cantrip Home is on, **Artifacts** sits next to **Tasks** in the browser
Remote, Mac Remote and the Windows app. It lists the documents and media Home
saved on the Mac, with thumbnails for images and videos. Images open in the
viewer; other files download. Each card's **Download** button saves the
original file, and artifacts in a folder add **Download folder** for the whole
folder as a zip (see [Saving artifacts on a client](cantrip-home.md#saving-artifacts-on-a-client)).
The browser fetches the file with the pairing token and hands it to its normal
download; the Mac Remote asks where to save it, starting in Downloads.
**Delete** asks first and removes the file from the Mac. **Create in Chat**
opens Home with "Create a " in the message box.

## Rename and protect remote tabs

In the Mac Remote view or browser, click the **...** beside a session tab to
edit its name and lock. In Cantrip Agent, long-press a session tab or open its
**...** actions menu, then choose **Rename Tab**, **Lock Tab**, or **Unlock Tab**.
Names and locks belong to the Mac session and appear on all connected clients.

Locked sessions cannot be closed or reset, even by an older client with stale
state. The host rejects these requests with HTTP 409. Normal sending, Stop,
Resume, and queue removal still work. Unlock before closing or clearing.
Update and reopen the host to enable these controls; updated Cantrip Agent
checks the `supportsTabMetadata` capability before editing.

Authenticated session snapshots include `customTitle` (empty for automatic
naming), `isLocked`, `mergeChildTabsWhenIdle` and `supportsTabMetadata`. To
edit, use `POST /api/v1/sessions/{sessionID}/metadata` with `customTitle`
(string), `isLocked` (boolean), `mergeChildTabsWhenIdle` (boolean: the tab's
finished child tabs merge only while it's idle, instead of as soon as they're
clean; see [Child tabs](sessions-and-council.md#child-tabs)), or any of them.
Omitted fields are unchanged. Whitespace in
names is normalized; blank restores automatic naming, and names over 80
characters are rejected without applying any part of the update.

### Reorder remote tabs

Mac Remote and browser tabs support drag reordering, move buttons in tab
settings, and Option/Alt + arrow keys (up/down in the Mac Remote sidebar,
left/right in the top strip). Cantrip Agent's drawer/sidebar provides drag
handles and **Move Tab Up/Down** actions. The order belongs to the Mac session
list and appears on every client. Remote tab lists keep their scroll position
during refreshes. Reordering requires the updated host's
`supportsTabReordering` capability; unsaved Private mode tabs remain hidden
from Remote.

### Group tabs into sections

Like Slack's sidebar sections, tabs can be filed under named sections. The Mac
keeps the sections, so every client shows the same ones; tabs not in a section
show under **Tabs**, after every section. Each device remembers which sections it has collapsed. A
collapsed section still shows the open tab and any tab that is working or
waiting for an answer.

- **New section:** the **New Section** button on every tab list (the folder
  button after **+** in the Mac panel and browser strip, beside **+** in the
  browser sidebar, and the last row in Cantrip Agent, Gateway and Windows)
  makes an empty section. Empty sections stay and show as headers you can drop
  tabs on. **New Section** is also in every section menu and in Move to Section
  (which files that tab in the new section).
- **File a tab:** **Move to Section** in its menu (the Mac panel's tab
  right-click, Cantrip Agent, Gateway, Windows), the **Section** picker in the
  browser's tab settings, or drag a tab onto a section's header (Mac panel,
  the Mac's Home window, Windows, browser). Dropping a tab beside another tab files it in
  that tab's section. A filed tab moves after the section's last tab.
- **Manage a section:** its header's menu (**…**, right-click, or touch and
  hold) has Rename, New Tab Here, Move Up/Down (Left/Right in the Mac panel),
  Delete, New Section and Edit Sections.
- **Delete a section:** from its header's menu. An empty section goes at once;
  one with tabs asks first. Its tabs move back to Tabs: deleting a section never
  closes a tab or touches its history.
- **Reorder sections:** drag a section's header onto another one (onto Tabs
  moves it last) in the Mac panel, browser, Mac Remote, the Mac's Home window and
  Windows, or touch and hold it, then drag, in Cantrip Agent. No list shows drag
  handles: touch and hold (or click and drag) the row itself; a still hold
  still opens its menu, which has Move Up/Down. In the browser and Windows, a focused header also moves with
  Alt+↑/↓ (Alt+←/→ in the browser's tab strip). **Edit Sections** (every
  section menu, and Move to Section) lists them all to rename, drag into
  order, move up or down, delete or add. Order and names sync to every device.
- The Mac panel's strip shows each section as a pill before its tabs, like the
  browser strip; ⌘2-⌘9 follow the strip's order.
- Names are 1 to 40 characters and unique (ignoring case); up to 50 sections.

API (`supportsTabSections`): `GET /api/v1/sessions` adds `sections` (`[{id,
name}]`, in order) and each tab's `sectionID`; `GET|POST /api/v1/sections`
(`{"name"}`), `PATCH /api/v1/sections/{id}` (`{"name"?, "position"?}`) and
`DELETE /api/v1/sections/{id}`; `POST /api/v1/sessions/{id}/metadata` takes
`{"sectionID": "<id>" | null}`; `POST /api/v1/sessions` takes an optional
`{"sectionID"}`; `…/move` files the moved tab in its target tab's section.

### Child tabs

A queued message can run in a child tab: a nested tab with its own git branch
that merges back into its parent (see
[Child tabs](sessions-and-council.md#child-tabs)). The browser Remote lists a
tab's queue under its conversation with each message's suggested plan, **Run in
child tab** and **Send now**. Child tabs are indented under their parent with
a line (the browser sidebar) or marked ↳ (the strip) and can't be dragged. The
parent shows one card per child with an expandable thread and, on a conflict,
the merge question. Cantrip Agent (iPhone, Duo), the Mac's Home window and
Cantrip Gateway for Windows do the same: plans and **Run in child tab** in the
queue sheet, indented child rows with a branch mark, the card and the child's
banner. Older clients show children as ordinary tabs and the card as text.

API (`supportsChildTabs`, `supportsChildConversation`, `supportsQueuePlans` on each session):
- `GET /api/v1/sessions/{parentID}/children/{childID}/conversation` returns
  `{conversation: {childID, parentID, title, isOpen, messages}}` with the full
  snapshot of every message (including `displayText`, generated `images`,
  `work`, `cards`, and `reasoning`) without restoring a closed/merged child
  tab. Read-only `GET /api/v1/sessions/{childID}/previews/...`,
  `/attachments/...`, and `/messages/{id}/reasoning|steps/...` continue to
  serve archived child tabs while their parent session is open and non-private.
- Queue items carry `plan` (`{kind: fork|batch|wait|queue, reason, title,
  repo?, readOnly?, autoFork?}`) while the tab works. `reason` is the row's
  chip, including why an eligible message waits (*Auto-forks when a child tab
  finishes (3 of 3 running for this tab)*). `autoFork` is `starting` while
  auto-fork starts it in a child tab and `waiting` while it waits for a slot
  or the Mac's resources; absent otherwise.
- A message sent with `mode: "queue"` from a paired client may auto-fork like
  one sent with Auto (see
  [Child tabs](sessions-and-council.md#child-tabs)); **Run in child tab** on
  any row starts it now, up to the caps.
- `POST /api/v1/sessions/{id}/queue/{queuedID}/fork` starts a child tab and
  returns `{session, childID}`; `409` with the reason when the caps are full or
  the message already left the queue. A session that can't fork now has
  `childTabsUnavailableReason`.
- A running or merging child has `parentID` and `child` (`{state, title,
  parentTitle, statusLine, branch?, baseBranch?, repoName?}`) and
  `supportsTabReordering`/`supportsTabSections` false; the list keeps it right
  after its parent.
- The parent's card is a message with role `assistant` and `childResult`
  (`{id, title, prompt, state, statusLine, summary, replies, files[{path,
  added, removed}], added, removed, branch?, baseBranch?, repoName?,
  mergeCommit?, conflictFiles, conflictExcerpt?, cleanFileCount, note?,
  actions}`); its `text` is a plain fallback.
- `POST /api/v1/sessions/{parentID}/children/{childID}/{action}` runs one of
  the card's `actions`: `open`, `requeue` (while it works: stop the child, drop
  its branch, put the request at the front of the parent's queue), `discard`,
  `resolve`, `keepParent`, `keepChild`, `leave`, `retry`, `merge`. It returns
  the parent session; `409` when the action no longer applies.
- Auto-fork: a child started on its own has `autoStarted: true` on its card and,
  while it works, the summary *Started automatically: …*; a requeued child's
  state is `requeued`. Unknown states read as their `statusLine`.

### Thread tags in Cantrip Home

When several threads are running in Home, they're drawn like inline replies
in Messages. A reply that belongs to a different thread from the message just
above it quotes the prompt that started its thread: a small copy of the
prompt, joined to the reply by a curved line in the left margin. A reply right
under its own prompt has no quote. The messages right after a quoted reply that
stay in its thread share its quote: the line runs on from the quote down the
margin past them and curves into the last reply, as a run of replies does in
Messages. Answers in the thread and empty replies stay in the run, but the line
always ends on a reply. A prompt whose replies other messages split up says
**N Replies ›** under it, counting every later message in its thread. Tapping
or clicking the quote or **N Replies** (or Enter or Space) opens the whole
thread over the blurred conversation: the prompt and every message in it,
whole, with **✕** (or Escape) to close. A handoff made in the thread brings the
tab's side of the work: the tab's replies, its questions and your answers
there (in the child tab, when the request moved into one), named after the tab
and placed just before the handoff's result card, or last while the tab still
works. Cantrip's own resume and Done when messages to the tab aren't shown.
**N Replies** counts Home's replies only. Opened from a quote, it scrolls to
that reply. The thread refreshes while open as replies arrive. The Mac supplies
the thread, so it opens even when the prompt is in older messages that haven't
loaded, and a tab's side even after the tab closed (private tabs never show). The
browser Remote, Cantrip Agent (iPhone, Duo), the Mac's Home window and Cantrip
Gateway for Windows show them; VoiceOver reads the quote as a button, "Reply
to: …", and the open thread as a modal with a **Close thread** button. There's
no reply box in the thread: a new message goes to Home as usual.

Every message records the prompt that started its thread, in every tab:
a prompt starts its own, a reply joins its prompt's, an answer to a question
joins the thread that asked, and a handoff's result card joins the thread of
the reply that made the handoff. A result from a background agent or shell
(`watch-*`, `side-*` or any other) gets its own reply bubble in the thread that
started it, instead of joining whichever reply is open. Messages from before
this change have no thread and never get a tag.

API:
- Messages carry `threadID` (the prompt's message ID) when known. Home's
  messages that need a quote also carry `thread` (`{id, prompt}`, the prompt's
  start on one line). Clients draw a quote's shared line from these: after a
  message with `thread`, every following message whose `threadID` matches, or
  that's an empty reply, is in its run; the line curves into the run's last
  message that isn't a prompt or an empty reply.
- Home's session details (every response with messages, each page included)
  carry `threadReplies`: `{promptID: count}` for every prompt in the
  conversation whose thread other messages split up, so clients can update
  prompts in pages they cached.
- `GET /api/v1/sessions/{id}/threads/{threadID}[?before={messageID}]` returns
  `{thread: {id, prompt: {id, text}, messages: [{id, role, text, author?,
  tabID?, tabTitle?}], hasEarlier, replyCount}}`: the thread's messages (only
  those before `messageID` when given), the latest 50, each up to 4,000
  characters, with `hasEarlier` when more were left out. Messages with `tabID`
  and `tabTitle` are a handoff's work in that tab (`role` `user` for your
  answers there); a tab's reply over the limit keeps its ending, where it says
  how the work went. `replyCount` counts Home's own messages, as `threadReplies`
  does. `404` when the prompt is gone.

### Home's Muse requests

A Muse request Cantrip Home wrote is a message with role `handoff`, author
`Muse` and `museRequest`: `id`, `title`, `text` (exactly what Send delivers),
`chat`, `state` (`waiting`, `held`, `sending`, `sent`, `replied`, `noReply`,
`cancelled`, `failed`), `statusLine`, `expiresAt` (seconds), `actions` (`send`,
`edit`, `cancel` while it's open, else empty), `sendLabel` (`Send`, or
`Send anyway` when the Privacy Gate held it), and `findings`, `edited`, `demo`
when set. `text` is a Markdown fallback for clients that don't draw it. The
buttons call `POST /api/v1/muse/requests/<id>/send|edit|cancel` (see
[Muse](muse.md#commands)); the iPhone app asks for Face ID before Send. Muse's
reply is a separate `handoff` message with author `Muse` and `muse`.

### Questions between tabs

When a tab's model or Cantrip Home asks another tab something with `cantrip tab
ask` (see [Look into other tabs](sessions-and-council.md#look-into-other-tabs)),
a temporary read-only copy of the tab asked answers it (a parent's `--steer` is
an ordinary user message in its child instead), and the asker gets a
card: a message with role `handoff` and `handoffResult` (the same object as
Home's handoff results) with `kind: "ask"`, `tabID`/`tabTitle` of the tab asked,
`summary` = the question and `detail` = its status, then the reply (up to 2,000
characters). `state` is `working` while it waits or runs, `needsInput` when that
tab waits for the user, then `completed`, `failed` or `cancelled`; the card
updates in place. These cards can appear in any tab, not only Home. The
browser Remote and the Mac panel label them *Asked …* / *Answer from …*;
Cantrip Agent, the Mac's Home window and Cantrip Gateway for Windows show them
with their usual handoff-result labels (*Done in tab*) until they read `kind`.
There's no Remote endpoint to ask or read a tab: both go through the Mac's
local `cantrip tab` command.

### Home handoffs in child tabs

A Home handoff whose queued request moved into a child tab (see
[Child tabs](sessions-and-council.md#child-tabs)) follows it. Its entry in a
Home message's `delegations` then has `tabID`/`tabTitle` of the child and
`childTab: {parentTabID, parentTabTitle, state, statusLine}`, where `state` is
the child's (`working`, `finished`, `merging`, `merged`, `conflict`,
`unmerged`, `noChanges`, `failed`, `stopped`, `discarded`) and keeps updating
after the handoff finishes until the merge outcome is final. Its result card's
`handoffResult` carries `tabID`/`tabTitle` of the child, `parentTabTitle`, and
`childStatus` once the child's branch has an outcome (it's also the last line
of `detail`). The browser Remote labels these cards *Working in child tab* /
*Done in child tab*; Cantrip Agent, the Mac's Home window and Cantrip Gateway for
Windows show the child's title and `detail` with their usual labels.

When Home asked for the child tab (`"childTab": true` in its handoff, or
`cantrip handoffs fork`), the entry also has `childTabRequest`: the child it
started in, or *Kept queued: …* with the reason it stays in the queue. A queued
entry's `latestStatus` includes the reason on its queue row (for example that
only Run in Child Tab starts it before the tab is free).

## Add access away from home

Use **Tailscale Serve**, not Funnel and not a router port-forward.
Serve makes the endpoint available within your tailnet, subject to its access
rules; Funnel would publish it to the internet.

1. Install and sign in to [Tailscale](https://tailscale.com/download) on the
   host and each client device. Ensure your tailnet rules allow access.
2. On the host, open Terminal and run `tailscale serve status` to inspect any
   existing Serve configuration before changing it.
3. If the root HTTPS endpoint is not already serving another app, run:

```sh
tailscale serve --bg http://127.0.0.1:8765
```

4. Replace `8765` if you changed Cantrip's **Port**. Follow any Tailscale
   instructions to enable HTTPS/Serve.
5. Copy the HTTPS origin printed by Tailscale, for example
   `https://your-mac.your-tailnet.ts.net`, into the client's optional Tailscale
   URL field. Use the origin without `/api`, a query string, or a token.
6. Save/connect again. On a phone, turn off Wi-Fi, leave Tailscale connected,
   and send a short prompt to confirm remote access.

If `tailscale` is not found, follow Tailscale's instructions for making its CLI
available. If the HTTPS root already hosts another service, do not overwrite
it; arrange a separate supported HTTPS origin/port first.

**Expected result:** native clients prefer the saved Tailscale HTTPS origin,
even on the same local network, and use paired LAN if Tailscale is unavailable.
Without a saved URL, they connect directly over LAN. HTTPS does not remove the
requirement for the pairing token.

### Automatic recovery and Tailscale-only mode

Automatic mode tries the saved Tailscale URL first and keeps it while it works.
It never probes or promotes LAN behind a healthy Tailscale connection, even
when Bonjour advertises the host. If Tailscale fails, reads can fall back to LAN;
independent read-only probes require two consecutive authenticated successes,
at least three seconds apart, before restoring Tailscale. They never hold up LAN
refreshes. Tailscale reads have a three-second total deadline, and failures back
off for 15 seconds.
LAN connection attempts and reads time out after two seconds, and failed LAN
routes back off for 30 seconds. Discovery changes do not clear these cooldowns.
If every route is cooling down, reads retry one route rather than waiting out
the whole cooldown. Late failures cannot displace newer successful requests.
Longer mutation and image-upload response deadlines remain in place.

The Mac Remote view switches upstream routes behind the same local bridge:
the selected session and unsent draft stay in the existing page. If no route
works, it reports the connection failure and retries reads as routes recover.
Web refreshes are coalesced so slow responses do not build a request backlog
or overwrite a newly selected session. Web reads have an eight-second deadline
that leaves time for the native bridge's HTTPS-to-LAN fallback.
Uncertain sends and other mutations are **not automatically replayed**. Check
the session before sending again; the host may have accepted the first request.

To bypass LAN, enable **Tailscale only (skip local network)** when pairing,
or use **Route > Tailscale only** in the Mac Remote header. Cantrip Agent has
the same toggle in Remote settings. A saved Tailscale URL is required; keep
Tailscale connected when using its HTTPS address. Choose **Automatic (Tailscale
first)** on the Mac, or turn off the toggle in Cantrip Agent, to allow
direct LAN as backup. LAN-only use remains supported without a saved URL.

For the browser client, connect the device to Tailscale, open the same HTTPS
origin, paste the pairing token, and click **Connect**. The browser saves its
token in that browser profile; use **Unpair** on shared devices. A browser
cannot connect directly to Cantrip's native LAN TLS service by opening the
Mac's IP address.

## Send a photo or screenshot from Cantrip Agent

**Requirements:** current versions of both apps and a host session that
advertises image support. Use a Claude, Copilot, or Codex backend on the Mac,
not Local Model. Updating only Cantrip Agent is not enough.

1. In Cantrip Agent, choose **Cantrip Remote** and select a session.
2. Tap the **+** (**Attach photos, videos or files**) beside the chat composer.
3. Choose **Photos** (one picker shows photos and videos together; select
   several) or **Paste Image**. Older hosts without file support also take
   images picked from **Files**.
4. Wait for **Preparing attachment...** to finish.
5. Tap a thumbnail to view the full image, or its **x** to remove it.
6. Add a question if desired, then send. An image-only message is allowed.

**Expected result:** up to **four images per message** are sent over the
authenticated connection. Cantrip Agent converts/resizes them to JPEG and
removes location metadata before upload; visible private information in the
image is not redacted automatically.

The host accepts at most 1 MB per JPEG and 2048 pixels per side. Use the
picker's prepared images rather than manually encoding oversized uploads.
Image uploads cannot be combined with `!shell` or `/skill` commands.

If the picker says **Update Cantrip on your Mac to attach images**, update
**and relaunch** the host. If it says to choose a supported backend, do that
on the Mac, wait for any Local Model run to finish, and refresh the session.
The browser and desktop Remote web view do not currently have this image
picker.

Image drafts are kept per session when sending fails. For **Message not
confirmed**, check the host transcript before retrying: an interrupted
connection may mean the result was not received, not that the host never
accepted the message.

Uploaded images remain on the host in
`~/.cache/Cantrip/remote-attachments/` so queued work and follow-ups can read
them. They are not automatically deleted after the reply.

With both apps updated, Cantrip Agent shows sent and queued attachments as
tappable thumbnails rather than Mac file paths, including older uploads still
referenced by the open session. The full-screen viewer fits the entire uploaded
image; pinch or double-tap to zoom, drag to pan, and tap **Done** to return.
If the Mac is unreachable or a file was deleted, the image shows a retry state.
Older Cantrip Agent clients keep the original prompt text unchanged.

The pairing-authenticated, read-only
`GET /api/v1/sessions/{sessionID}/attachments/{uploadID}/image-{1...4}.jpg`
returns the uploaded JPEG as base64 JSON (`data`); append `/thumbnail` for a
320-pixel preview. Only stored upload IDs referenced by that public session's
user messages or queue are available, never arbitrary filesystem paths.
Image reads and downsampling run off the main actor. Cantrip Agent keeps a
bounded in-memory cache, clears it on pairing changes, and uses the same
Tailscale-first/LAN-fallback routing as other read-only requests.

## Live agent browser preview & interactive frontend inspector

When a reply uses tools from the MCP server named `agent_chrome` (or, in older
history, `browser`) that drives a dedicated, agent-only Chrome, clients show a card under that reply with a live
picture of the tab the agent is working in while the reply is streaming and a working tab is active. Once the
agent closes its working tabs (returning to the orange start page) or the reply finishes, the Mac stops the
DevTools stream (`404` on `/api/v1/browser/frame`) and clients hide the live card automatically. After a turn ends,
iOS/iPhone Duo and macOS Home Window offer an on-demand **Inspect Page** control (inline under the latest
browser reply, in the tab menu, and in the macOS Home Window toolbar on web/localhost tabs) to reopen Agent
Chrome on any non-private page.

- The browser MCP server records its current tab in
  `~/.local/share/agent-browser/active.json` (`targetId`, `url`, `title`, `tool`,
  `updatedAt`). Cantrip streams that tab through Chrome DevTools on
  `127.0.0.1` (port 9333; change it with
  `defaults write <bundle id> browserPreviewCDPPort -int <port>`) while a client
  is watching, and stops 10 seconds after the last request.
- It uses Chrome's screencast, which sends a frame only when the page repaints
  and never changes the window. A tab in the background paints nothing, so while
  it's hidden Cantrip takes plain screenshots of it instead (no clip, so the
  window isn't touched and the tab stays in the background).
- `GET /api/v1/browser` returns the current tab, whether the agent used it in
  the last two minutes (`active`), whether a non-private tab is open for
  on-demand inspection (`inspectable`), and `supportsInspector: true`.
- `GET /api/v1/browser/frame?width=N[&after=<seq>][&onDemand=1]` returns a JPEG
  (base64 in JSON, width 240–1920) with `seq` and viewport dimensions. Add
  `&after=<seq>` to wait for the next change (up to 8 s); add `&onDemand=1` to
  inspect an open non-private tab after a turn ends.
- `POST /api/v1/browser/pick` accepts normalized viewport coordinates
  `{"x": 0..1, "y": 0..1, "onDemand": true}` and runs strictly read-only CDP
  calls (`Page.getLayoutMetrics`, `DOM.getNodeForLocation`, `DOM.getBoxModel`,
  `DOM.describeNode`, `DOM.getOuterHTML`, `CSS.getComputedStyleForNode`, plus
  side-effect-free `Runtime.callFunctionOn(..., throwOnSideEffect: true)`) to
  return the unique CSS selector, `data-testid`/component hints, scrubbed &
  truncated outer HTML, viewport & normalized bounding boxes, curated computed
  layout styles, and a padded CoreGraphics-cropped element JPEG.
- `GET /api/v1/browser/diagnostics[?onDemand=1]` exposes a strictly in-memory
  30-item ring buffer of passive `Runtime.consoleAPICalled` (`error`/`warning`),
  `Runtime.exceptionThrown`, `Log.entryAdded`, `Network.loadingFailed`, and HTTP
  `4xx-5xx` `Network.responseReceived` entries. Auth headers, cookies, URL
  userinfo, sensitive query params, OAuth fragments, and bearer/JWT/provider
  tokens are scrubbed before storage; buffers are never persisted to disk and
  are wiped immediately on target switch or private navigation.
- Strictly read-only. It never clicks, types, or navigates. Unattached frames
  and diagnostics stay in memory only; attaching from the expanded inspector
  (**Attach to Prompt**) queues a structured context chip (with untrusted-data
  framing and optional cropped element JPEG) above the composer until sent.
- Private pages are never captured or inspected: browser-internal schemes
  (`chrome://`, `chrome-extension://`, `devtools://`, `file://`, `view-source:`,
  `about:` except idle `about:blank`, `javascript:`, `blob:`/`filesystem:`
  wrappers around private origins), password-manager vaults, and tabs marked
  `policy: "block"`.
- `make test-browser-preview` tests coordinate mapping (scroll & browser zoom),
  privacy/header/query/HTML scrubbing, JPEG cropping, and ring-buffer bounding;
  `make test-browser-preview-live` checks streaming against a throwaway Chrome.
- Turn it off with `defaults write <bundle id> browserPreviewEnabled -bool false`.
- Activities from that server carry `"browser": true` in session history, so
  clients don't have to match backend-specific tool names (`agent_chrome-…` on
  Copilot, `mcp__agent_chrome__…` on Claude Code; older history used `browser`).
- OpenAI models reserve the `browser` tool namespace and refuse a whole request
  that has an MCP server called `browser`. Cantrip gives any server named after
  an OpenAI tool namespace (such as `browser`, `python` or `functions`) to every
  backend as `<name>_mcp`, and logs it once.

## Generated image previews in Cantrip Agent and the browser Remote

With the Mac host reopened, screenshots and generated images can appear
**inline in assistant replies**, in their original Markdown position, in an
updated Cantrip Agent, the browser Remote and another Mac's Remote tab. Tap or
click a preview to open the full-screen viewer, and tap **Done** (or press
Escape) to return. In Cantrip Agent, pinch or double-tap to zoom. In the
browser Remote, choose **Actual size** or click the image to zoom to full
resolution, then scroll to pan. Loading failures show a retry action.

A PNG or JPEG anywhere on the Mac previews when an assistant reply references
it: `/tmp`, `~/Desktop`, a project's build output, hidden folders and symlinked
folders all work, at any depth. New output is best saved under
`~/.cache/Cantrip/` (subfolders are fine, for example
`~/.cache/Cantrip/job-apply/form-part1.jpg`) or in the session's Copilot files
folder (`~/.copilot/session-state/{cliSessionID}/files/`). Then include a
standalone Markdown image in the assistant's reply:

```markdown
![Landscape preview](~/.cache/Cantrip/landscape-preview.png)
```

Absolute paths, `~/` paths and local `file:` URLs work; relative paths don't. Use
`<...>` around paths containing spaces or parentheses. An ordinary Markdown link
to an eligible image (`[Open full size](/path/to/image.png)`) opens the same
full-screen viewer instead of a dead Mac file link. Up to eight distinct images
(previews and links together) are presented per message. Code blocks, inline
code, remote URLs and `..` paths do not authorize preview reads, and neither do
Cantrip's own folders under `~/.cache/Cantrip/` (`chats`, `home`, `maintenance`,
`notifications`, `recovery`, `remote-attachments`, `remote-previews`,
`remote-videos`, `runs`; matched case-insensitively), which hold per-session
uploads, preview caches, transcripts and Home's state. Home's own replies also
preview its artifacts in `~/.cache/Cantrip/home/artifacts/`. Private Local keeps
its existing text-only output behavior.

Any tab or Home may preview any other tab's images, so a reply that shows
another tab's screenshot works. Cantrip still records each tab's CLI session IDs
in `~/.cache/Cantrip/session-output-folders.json` (owner-only, at most 64 per
tab; private-mode turns are not recorded) so those folders count as the tab's
own. Finished Home background runs hand their folders to the background log with
their messages, and deleting a tab forgets them. Copilot sessions get this
guidance in their system message; Claude Code has no per-session output folder,
so `--append-system-prompt` points it at `~/.cache/Cantrip/` for new files.

The host preserves original transcript text and adds `displayText` with
`cantrip-preview://image/previews/{messageID}/{hash}.jpg` references plus `images`
metadata (`id`, `altText`). In `displayText`, a blank line separates each image
line from adjacent text, so `**Before**` directly above `![...](...)` still shows
the image as its own block. The pairing-authenticated read-only route
`GET /api/v1/sessions/{sessionID}/previews/{messageID}/{hash}.jpg` returns
base64 JPEG JSON (`data`); append `/thumbnail` for a 960-pixel inline preview.
Each request requires that assistant message to remain in the same public
session, including when serving a cached image. No client-supplied file path is
accepted. Reads resolve symlinks and apply the reserved-folder rule to the real
location, then open each folder from `/` without following links, so a link (or a
folder swapped for one) can't reach a reserved folder. A session-owned folder that
is itself a link elsewhere grants nothing. Hard links, non-images and oversized
sources are rejected.

Waiting **questions** ("Copilot needs your answer") preview images the same
way, in tabs and in Cantrip Home background runs. Each pending question in
`pendingInputs`, `GET /api/v1/sessions/{sessionID}/input`, the tab list's
`homeInputs` and the Background list's run `inputs` carries `displayText` and
`images`, with the request ID in place of the message ID. The preview route
accepts that ID only while the question is waiting in that session. Once
answered, the question's transcript copy keeps the request ID, so its previews
keep their IDs and cached copies. Approvals, sign-ins and passwords never get
previews. Clients render the question as Markdown with its images in a compact
row of thumbnails above the answers. A bold or heading label directly above an
image becomes that thumbnail's caption. Tap or click a thumbnail for the
full-screen viewer.

Image reads and conversion run off the main actor. Source files are limited to
30 MiB, 64 million pixels and 16,384 pixels per side. Delivery is re-encoded
without source metadata, at most 4096 pixels per side and 4 MiB. The first
successful read stores an owner-only copy in
`~/.cache/Cantrip/remote-previews/{sessionID}/{messageID}/`; it survives source
cleanup and host restarts. These cached copies are not automatically deleted.
Previously linked screenshots work if their original files still exist when
first loaded. Neither a public upload nor a temporary Safari gallery is needed.

The browser Remote fetches the same routes with its pairing token and shows
each image as a `data:` URL, loading thumbnails only as they scroll near view
and keeping loaded previews across transcript refreshes. Images other than
`https:`/`http:` URLs and these previews, such as a Mac path in a subdirectory,
show their description instead of a broken image. iPhone uploads appear as
thumbnails under the prompt, with the upload marker removed from its text.

## Send a video for analysis from Cantrip Agent

With both apps updated and the host reopened, use **+ > Photos** and pick a
video alongside any photos. Attach one standard MOV/MP4 per message, up to
**100 MB and five minutes**; hosts that advertise `supportsMixedAttachments`
take it together with up to four photos and five files (older hosts take a video
or images, not both). Preview it locally, add a question or send it alone, and
use the preparation/upload progress and Cancel controls as needed.
Videos need a Claude, Copilot, or Codex backend and cannot be sent with shell
or slash commands.

Cantrip retains the exact original, including audio and metadata, under
`~/.cache/Cantrip/remote-videos/{sessionID}/{uploadID}/`. SHA256 verification
and AVFoundation decoding precede prompt delivery. Four oriented JPEG frames
and their actual timestamps provide a sparse visual overview; the agent
receives the original path for deeper tool-based analysis. This does **not**
pretend to watch every frame or automatically transcribe audio. Sent/queued
messages include the description and existing tappable image thumbnails.

Session snapshots advertise `supportsVideoAttachments`. Paired
`GET /api/v1/sessions/{id}/videos/{uploadID}` reads the confirmed upload offset.
`PUT` to the same path uploads at most 1 MiB of binary data, with query metadata
`offset`, `totalBytes`, `format`, `name`, and `sha256`. Repeated offsets must
contain identical bytes; holes, conflicting metadata, and oversized chunks
are rejected. The manifest acknowledges only synchronized bytes, allowing
safe retry/failover and recovery across a host restart.
`POST .../videos/{uploadID}/prepare` verifies the original and creates the
durable preview once. These calls never send a prompt. The final one-shot
`POST .../messages` includes `videoID`, `text`, and `mode`; normal queue,
Auto, redirect, and injection behavior applies. Private/other-session uploads
are not accessible.

Video transfers use an independent route reader because their operations are
idempotent; they do not hold the polling/mutation gate. Final prompt mutations
are never blindly replayed. Upload writes/preparation allow 60 seconds per
request; existing lightweight connection budgets are unchanged.
Mobile drafts remain available after a failure/cancel while the app is alive.
Pausing/backgrounding cancels an unfinished upload; no background-delivery
promise or persistent mobile outbox is implied.

Sent originals and frames remain for queued/recovered work. Unsubmitted
uploads reserve at most 500 MB; abandoned uploads older than 24 hours are
reclaimed when starting a new upload. These limits do not truncate videos.

## Send files from Cantrip Agent

Use **+ > Files** to attach any document (PDF, text, spreadsheet, archive...):
up to **five files per message, 100 MB each**, alone or with photos and a
video. Files need a Claude, Copilot, or Codex backend and cannot be sent with
shell or slash commands. Folders and packages must be zipped first.

Cantrip Agent copies each picked file and its SHA-256 before upload. The host
keeps the exact original at
`~/.cache/Cantrip/remote-attachments/{sessionID}/{uploadID}/{name}` (the name's
path separators, control characters and leading dots are removed) and adds one
line per file to the prompt naming that path, so the agent reads the file with
its own tools. Clients show the line as **📎 name**; nothing on the Mac opens
or parses the file.

Session snapshots advertise `supportsFileAttachments`. Paired
`GET /api/v1/sessions/{id}/files/{uploadID}` reads the confirmed offset, and
`PUT` to the same path uploads at most 1 MiB with query metadata `offset`,
`totalBytes`, `name`, and `sha256`, with the same replay, ordering and restart
rules as videos. Uploading never sends a prompt; the final one-shot
`POST .../messages` lists `fileIDs` (with optional `videoID` and `images`), and
the host verifies each file's size and SHA-256 before delivering it. Unsent
file uploads share a separate 500 MB budget and expire after 24 hours.

## Interactive MCP App views remotely

When the Mac shows an [MCP App view](backends.md#interactive-mcp-app-views),
such as a Mobbin screen gallery, the browser Remote, another Mac's Remote tab
and an updated Cantrip Agent show it above the reply too. Galleries scroll
sideways, and tapping a screen opens it on Mobbin. If a browser blocks the new
tab, use the **Open ...** link under the gallery. A message a view asks to send
opens a confirmation with the exact text first. Views are hidden everywhere
while **Show interactive MCP App views** is off on the Mac.

Session messages include only small `apps` summaries (`id`, `serverName`,
`toolName`, `title`, `prefersBorder`). Pairing-authenticated routes under
`/api/v1/sessions/{sessionID}/apps/{appID}` serve the rest:

| Route | Purpose |
|---|---|
| `GET` | Full view payload (HTML, CSP, tool input and result) for native clients |
| `POST .../view` | Single-use `/mcp-app/{token}` address for a browser frame, valid for one minute |
| `POST .../request` | `tools/call`, `tools/list` or `resources/read` on the view's own server, through the tab's live Copilot session |
| `POST .../message` | Approved message text; sent as a labelled prompt, never a `!` or `/` command |
| `POST .../context` | Context for the next prompt (`text`, or `null` to clear) |

The browser loads each view from its single-use address in a frame sandboxed to
an opaque origin (`allow-scripts allow-forms`, never `allow-same-origin`), and
the response's CSP repeats that `sandbox` directive. The view therefore cannot
read the Remote page, its stored pairing token or the paired API, even if
opened directly. It can load only the domains its server declared. If it
navigates away, the Remote page closes it. Cantrip Agent renders views the way
the Mac does, in an isolated origin inside its own web view.

Another Mac's Remote tab reaches the host through a local bridge, which keeps
the host's own `Content-Security-Policy` for each response. Earlier Cantrip
builds replaced it with the Remote page's policy (`frame-ancestors 'none'`),
so galleries there stayed blank; update Cantrip on the Mac that opens the
Remote tab to show them.

## Monitor subagents remotely

When a Copilot reply starts [subagents](backends.md#monitor-subagents), the
browser Remote, another Mac's Remote tab and an updated Cantrip Agent show a
live card for each one, with the same status, current activity,
elapsed time, steps and tokens as the Mac. Running cards stay pinned at the
bottom of the chat (above the composer in Cantrip Agent) so they don't scroll
away as the reply grows. When a subagent finishes, its card moves into its
reply at the point it ended, after the paragraph that was being written.
Older Cantrip Agent builds show finished cards before the reply's text. If a
reply has more than three
subagents, finished ones collapse under **N finished subagents**. **Stop** asks
for confirmation, then cancels only that subagent.

Session messages include a `subagents` array (`id`, `agentID`, `name`,
`agentType`, `summary`, `status`, `startedAt`, `finishedAt`, `intent`,
`currentStep`, `steps`, `tokens`, `recentSteps`, `reasoning`, `canCancel` and
more).
`POST /api/v1/sessions/{sessionID}/subagents/{agentID}/cancel` stops one. It
returns `{"cancelled": true}`, or `{"cancelled": false}` if the subagent had
already finished. It returns 404 if the subagent isn't in that conversation, and
409 if it can't be stopped, for example because it finished or the tab's
backend isn't Copilot.

## Reasoning steps

Assistant messages include `reasoning`, the reply's reasoning split into titled
steps (`title`, `text`), next to the complete `thinking` text. Cantrip starts a
new step for each reasoning block, usually one per model call. A line that is
only a bold heading, as in GPT reasoning summaries, also starts a step. Other
steps are titled by their first sentence. Each subagent's `reasoning` holds its
last 8 steps. Cantrip Agent shows these steps instead of tool calls.

## Progress notes and the answer

Text a reply writes before its last tool call is progress notes ("Checking the
log first."); the text after it is the answer. Cantrip records where each tool
call started and starts the text after a tool call on a new paragraph, so the
split always falls between markdown blocks. Assistant messages with notes
include `work`: `noteBlocks` (how many leading blocks are notes, counted the way
subagent `textBlock` counts them), `notes` (runs of notes between tool calls),
`steps` (tool calls) and `hasAnswer` (whether any text follows the last tool
call yet). Every client folds the notes into one row above the answer: while
the reply runs it reads **Working** with the latest note; when it finishes it
reads **3 notes · 12 steps**, and tapping or clicking it shows the notes in
smaller, dimmer text. A finished reply that ended on a tool call (a question
for you, or a run that stopped) uses its last note as the answer and folds the
earlier ones. Replies saved before this, and Private Local replies, show as before.

Reply text selects like a document on every client: a selection can run across
paragraphs, list items and headings, and copies as plain lines. Code blocks and
images keep their own boxes. Tables are grids: each column is as wide as its
cells on one line, narrowed to fit the reply by wrapping between words (never
inside one), and a table too wide even then scrolls sideways. In Cantrip Agent,
the Mac's Home window and the Mac panel each cell selects on its own and its menu adds
**Copy Table**, which copies the whole table as tab-separated columns; in the
browser and Windows clients a selection across the table copies the same way.
VoiceOver reads each row as its cells in order, each after its column's heading.

### Checkpoints in a reply

A long turn's context checkpoint (the `cantrip-checkpoint` block the agent
writes before continuing in a fresh context) shows as one collapsed
**Checkpoint, part N** row where it was written, in the answer or among the
progress notes. It folds as soon as its opening line arrives and opens to the
whole text. This is display only: `message.text` keeps the raw block, so search,
`cantrip tab read` and older clients are unchanged. The text is not cut in the
host because live `textDelta` frames are merged by position in the raw reply, and
`work.noteBlocks` counts its blocks. Each client splits it instead
(`ReplyCheckpoints.swift`, `RemoteWebApp+ReplyCheckpoints.swift`,
`replyCheckpoints.ts`), all tested on `Specs/turn-events/reply-checkpoints.v1.json`.

## Web link previews and inline place cards

When an assistant reply contains public HTTP/HTTPS links outside code blocks,
Cantrip resolves Open Graph / Twitter Card metadata and includes up to three
`linkPreviews` items (`id`, `url`, `title`, `domain`, optional `siteName`,
`imageID` and `iconID`) on the message snapshot while **Show web link preview cards under
replies** is enabled on the Mac. Loopback, LAN, Tailscale (`*.ts.net`), private
IP ranges, `*.local`, `file:`, credentialed URLs, and signed/token query
strings are never unfurled. Paired clients load cached preview images through
`GET /api/v1/link-previews/image?id=<imageID>` (`{"data": "<base64>"}`, or raw
image bytes with `raw=1`).

`iconID` is the site's icon, loaded the same way and drawn small beside the domain.
The Mac picks the page's largest `apple-touch-icon`, else its largest raster `rel=icon`
(PNG, WebP, JPEG or GIF before ICO; SVG and mask icons are skipped), else `/favicon.ico`,
trying at most three. It fetches them like the page (same URL and DNS checks, redirects,
size cap, no cookies), re-encodes the one that works as a 96 px PNG on white, and caches
it once per site; a site with no usable icon is tried again a day later. Clients only ever
get that PNG, never the site's bytes; a card without an icon looks as before.

Every card on a reply is also sent as generic blocks in `cards` (main card first, then link
cards), which current clients draw instead of the per-type keys below; see [Cards](cards.md).
Those keys stay for older clients.

When a reply ends with a fenced `places` or `cantrip-places` JSON block naming
real-world places, Cantrip strips the block from the visible text, resolves the
places through Apple MapKit and OpenStreetMap (`Nominatim` / `opening_hours`),
and attaches a `placeCard` object (`query`, `near`, `places` with `id`, `name`,
`latitude`, `longitude`, optional `category`, `address`, `rating`,
`reviewCount`, `priceDisplay`, `isOpenNow`, `phone`, `website`, and
`directionsURL`). Native Apple clients render the card with MapKit; web and
Windows clients render an interactive slippy map backed by the Mac's cached
OpenStreetMap tile proxy at `GET /api/v1/map-tile?z=<z>&x=<x>&y=<y>` (or
`format=json` for base64 JSON). Every client fits the map so each pin and its
label sit in the area the floating place list doesn't cover; on a narrow card
the list moves under the map instead. Focusing a place centres it in that area.

A reply with a `placeCard` gets no `linkPreviews` for links the map already
covers: a link to a place's website (same domain or a subdomain; on shared hosts
such as facebook.com, under the place's own page) or a Markdown link whose label
names a place. Other links, such as a form or an article, keep their cards, and
the three-card limit counts only those. The Mac applies this when it builds the
snapshot, so replies saved before the rule show the same cards on every client.

### Weather cards

When a reply ends with a fenced `weather` or `cantrip-weather` JSON block
(`{"place": "Portland, OR"}`, or `{}` for where the user is), Cantrip strips
the block and attaches a `weatherCard` built from [Open-Meteo](https://open-meteo.com/)
data, never from numbers the model wrote. The place is geocoded on the Mac; with
no place, the card uses the location the paired device sent with the message,
then the Mac's own location (**Share my location as context**), and its
`placeNote` says whose location it is ("Your iPhone's location", "The Mac's
location"). Open-Meteo only receives coordinates rounded to about 1 km, with no
cookies; a forecast is reused for 10 minutes and a geocoded place for a day.
Temperatures follow the Mac's temperature unit setting (°F for US regions).

`weatherCard` has `place`, optional `placeNote`, `status` (`ok` or
`unavailable`), `unit` (`F` or `C`), `attribution` and `attributionURL`. With
`status: "unavailable"` it has only a `message` (no place found, or Open-Meteo
unreachable) and clients show **Forecast unavailable** with it. With `ok` it
also has `timeZone`, `updatedAt`, `current` (`temperature`, optional `feelsLike`,
`condition`, `symbol`, `code`, `isDay`, optional `precipitationChance`), `today`
(`high`, `low`, optional `precipitationChance`), `hourly` (now plus the next 12
hours: `time`, `label`, `temperature`, `condition`, `symbol`, optional
`precipitationChance`) and `daily` (10 days: `date`, `label`, `high`, `low`,
`condition`, `symbol`, optional `precipitationChance`). Labels ("Now", "3 PM",
"Today", "Mon") are in the place's time zone; `symbol` is an SF Symbol name the
web and Windows clients map to their own icons.

A reply with a `weatherCard` gets no `linkPreviews` for weather sites (a host
or path with "weather" or "forecast", or a known forecast site), since the card
already shows the forecast. Models are taught the block in every tab's system
message and in Cantrip Home's protocol, and `cantrip weather [PLACE] [--json]`
prints the same forecast from the same cache, so numbers a reply quotes match
its card.

## Use the device's location

Ask "what's the weather today?" or "coffee near me" from a paired device and the
answer can be for where that device is, not where the Mac is. Each client has a
**Share location** setting, off by default: Cantrip Agent (iPhone, iPhone Duo,
and Apple Watch) and Cantrip Gateway for Mac in Settings, Cantrip Gateway for
Windows in Settings, and the browser Remote with the location button beside
**Send** (filled while sharing is on; the browser needs the Mac's secure
Tailscale address).
Clients ask for location only while the app is in use, never in the background. The Mac app's own Remote tab
shows the browser setting, but its embedded web view may not get a location from
macOS; its messages then go without one. Cantrip for Windows has its own
**Settings → Location** (for both local Windows hosting and remote Macs).

While it's on, each message you send carries the device's location, rounded to
about 1 km unless you also turn on **Precise location**, its time zone, and a
place name such as "Mountain View, CA" (the Mac names the place with Apple's
geocoder when a browser or Windows PC sends only coordinates). A fix is reused
for up to 15 minutes. The Mac adds a short note to that message's prompt for the
model, on every backend: use this location for anything that depends on where
you are, name the place in the reply, and set a places card's "near" to it. A city
or address you state in the conversation wins over it, until you state another.

While it's off, or with a device or Mac version that doesn't send one, the note
says where you are isn't known. For food delivery, rides and places near you, the
model uses the city or address you stated in the conversation; if you stated none
it asks, or offers that you turn on **Share location**. It never assumes the Mac's
city. Only weather and local time fall back to the Mac's own location (from
**Share my location as context** in the Mac's settings), and the reply says so.

Uber Eats results are for the delivery address they name. If that address can't be
set, or Uber Eats answers with another city, you get an error and no restaurants.
From a shared location or a city, results name only the city; that name stays in the
chat with the results, as a forecast's place does. The Uber Eats page in the Mac's agent
browser also keeps the last delivery location in its own cookie until another is set.
In a voice call only what you say aloud counts as a place, not the words on a button.

The location travels only over the paired connection, with that one message. It
isn't shown in the chat, saved with the conversation or its run journal, written
to Cantrip's log, memory notes or Home tasks, and the model is asked not to save
it either. A backend's own transcript of the conversation keeps the prompt it was
sent, as it does for any message. `POST /api/v1/sessions/{id}/messages` takes it as
`"location": {"latitude", "longitude", "label"?, "accuracy"?, "precise"?,
"timeZone"?, "age"?, "device"?, "battery"?}` (session snapshots report
`supportsClientLocation`); a malformed object is refused with `400`, and a fix
older than 15 minutes is ignored.

For Apple Watch clients, the Mac host can also optionally forward incoming Watch
GPS fixes asynchronously to a local Home Assistant instance's
`device_tracker.see` service (`POST /api/services/device_tracker/see`, omitting
`location_name` so Home Assistant resolves zones automatically) when configured
in `~/.config/cantrip/home-assistant.json` (mode `0600`) with `enabled`,
`baseURL`/`token` (or `envFile` supplying `HA_URL` and `HA_TOKEN`),
`defaultDevID`, optional per-watch `deviceIDs`, and optional `hostName`.

## Generic ACP Agent Profiles

Pairing-authenticated `GET /api/v1/acp/profiles` and `POST /api/v1/acp/profiles`
let Mac, Home Window, Cantrip Agent iOS, and Web Remote clients manage generic
Agent Client Protocol (JSON-RPC 2.0 over stdio) agent profiles stored in
`~/Library/Application Support/Cantrip/acp-profiles.json` (`0600`).

- `GET` returns `{defaultProfileID, profiles, presets, message?}` with each
  profile's `id`, `name`, `executable`, `arguments`, optional `workingDirectory`,
  `envKeys` (key names only; secret values are never sent back over REST),
  `presetID`, `enabled`, `available`, `resolvedExecutable`, and `commandSummary`,
  plus built-in presets (`opencode`, `gemini`, `cursor`, `kiro`).
- `POST` accepts `{"action":"detect"}`, `{"action":"setDefault","id"}`,
  `{"action":"delete","id"}`, or `{"action":"upsert","profile":{...},"setDefault"?}`.
  Hidden environment secrets are preserved on metadata edits only when `executable`
  and `arguments` are unchanged, and cleared automatically if the binary or
  arguments change. Working directory overrides must pass workspace-root validation
  (broad roots such as `/` and `~` are rejected).

## Understand what is available remotely

| Situation | Behavior |
|---|---|
| Host screen locked, user still signed in, Mac awake | Remote can stay available; GUI-dependent tasks may need the Mac unlocked |
| Host asleep, logged out, powered off, or waiting at pre-login/FileVault | Remote is unavailable |
| Private session | Not exposed to Remote clients |
| Local screenshot, selection, or file staged in Cantrip | Not automatically consumed by a Remote prompt |
| Host calendar | Not automatically added to a Remote prompt |
| Host location | Named only as the fallback for location-dependent questions from a device that doesn't share its own (see below) |
| Existing session messages or enabled memory | Can still provide context; Remote is not a clean-room conversation |

Remote access is not a separate low-privilege account. An action-enabled host
agent can still access data through its tools when instructed.

## Revoke access or disconnect

To revoke **all existing pairings**, click **Regenerate** beside the token on
the host. Pair clients again with the new token.

To stop accepting Remote requests, turn off **Remote control daemon**.
To forget one client's saved credentials, use **Clear Remote Connection** in
Cantrip Agent or **Unpair** in the web client. Forgetting a client does not
rotate the host token.

For failures, follow [Remote connection troubleshooting](updating-and-troubleshooting.md#remote-will-not-connect).
