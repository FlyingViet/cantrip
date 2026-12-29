[User Guide](README.md) / Permissions, privacy, and memory

# Control what Cantrip can do, see, and remember

**Platform: macOS.** Windows has separate
[action and screen-sharing controls](windows.md).

## Let an agent make changes

**Act on my behalf** is off by default. Enabling it allows unattended actions
such as shell commands, file edits, and sending messages, except what the
[agent policy](#set-what-agents-may-do) blocks or asks about. For Codex, it
removes the sandbox but still sends each action to Cantrip's policy. Treat this
as granting powerful access to your user account, not merely unlocking better
answers.

1. Select the intended project with the **folder** button.
2. Open the **gear** (Settings › **Models** › your backend) and review its permissions.
3. Enable **Act on my behalf** only for work you trust the agent to perform.
4. Specify limits in the request and review the resulting changes.
5. Turn the option off when you no longer need unattended actions.

Cantrip Home and its scheduled tasks follow the same choice on Copilot and
Claude Code: with **Act on my behalf** on (or Claude's **Allow everything**),
background runs approve tools and commands without pausing for you. Cantrip
still refuses its blocked commands (administrator commands, erasing disks or
the home folder, piping downloads into a shell, stopping Cantrip, and writing
Home's own state) under every setting. It judges what a command actually does:
words inside heredocs, quoted text or notes being written don't count, and
relative paths are checked in the folder a `cd` moves to. Deletes Cantrip
can't resolve (a script's `rm "$f"` or `rm -rf "$OUT/dist"`) and input typed into
a running task are approved too. The one exception is a recursive delete
through a variable that could reach the home folder or a system folder if the
variable is empty or holds the home folder (`rm -rf "$DIR"`, `"$DIR/"`,
`"$DIR/Documents"`, `~user`, `..`): that still waits for you. Local models keep
Home's approval pauses.

Turning off that one switch is not a universal lock:
Claude's **Permissions** may independently allow edits/everything, and
Copilot's **Allow all tools** also grants unattended tool use. For
least-privileged chat, use Claude **Safe**, leave Copilot **Allow all tools**
off, and leave **Act on my behalf** off.

Explicit `!` commands, terminal commands, skills, and approved plugin processes
are separate execution paths. The working directory is not a filesystem
sandbox, and a prompt such as "do not edit files" is not an OS access control.

## Set what agents may do

Cantrip keeps one agent policy for every tab, child tab and Cantrip Home run,
on every backend (Claude Code, Copilot, Codex, Antigravity, Copilot Remote and
local models). Each rule **allows**, **asks** about or **denies** a tool call.
Deny beats ask and ask beats allow, so switching backends or falling back to a
backup never changes what an agent may do. Anything no rule covers runs when
**Act on my behalf** is on and asks when it's off.

Cantrip checks each call on the Mac before the backend runs it, also with **Act
on my behalf** on. A denied call shows as a failed step named "Blocked by
Cantrip policy" with the rule's reason, and the agent is told not to try
another way. An ask rule shows the usual approval card on every paired client;
approving lets the same action repeat for the rest of that reply.

Open **Settings › Agent policy** on the Mac, or **Agent Policy** in a tab's
menu in the browser/Mac Remote, to turn rules on or off, change their effect,
remove them or add one. The rules live in
`~/Library/Application Support/Cantrip/policy.json` (Settings › **Open File**).
A rule matches any of these, limited by optional `hours` (`"21:45-22:50"`),
`repos` (a folder or origin repository name) and `unlessGitAuthor`:

- `commands`: words a command starts with (`"git push"`), with globs, `re:` for
  a regular expression, or `@cantrip-restart`. Cantrip reads commands inside
  `bash -c`, `eval`, heredocs fed to a shell, and after `cd`, `sudo`, `timeout`
  and `xcrun`.
- `paths` with `access` (`write`, `delete`, `read` or `any`); `$WORKTREE` (the
  tab's folder), `$PROJECT` (its git repository), `$TMP` and `~` expand.
- `deletesOutside`: deletes whose targets fall outside these folders. Cantrip follows
  the paths through `xargs`, loops, variables, `find -delete` and `-exec`, `trap`,
  and shell scripts the command runs. When it can't tell what would be deleted
  (`rm -rf "$OUT"` with `OUT` set elsewhere, a list read from a file), it counts as
  outside; so does a script it can't read, or text piped into a shell. It goes by
  the words of the command: deletes inside another language (`python3 -c …`),
  through a link, or of something the agent first moved into its folder aren't seen.
- `mcp` (`server/tool` globs), optionally only tools whose names contain one of
  `verbs` (`send`, `delete`); `tools` (such as `WebFetch`); `kinds` (`shell`,
  `write`, `read`, `url`, `mcp`).
- `privacyScan` on an ask rule for `git push` scans the commits the push would
  send (those not yet on that remote's branches) for email addresses, private
  network addresses, tailnet names and your `privateTerms`. When the scan reads
  every outgoing commit and finds nothing (or there's nothing to send), the push
  runs without asking, and `~/Library/Logs/Cantrip.log` records it with the
  scan's summary ("policy: … auto-approved … after a clean privacy scan").
  A new branch is scanned too, also when the same command line makes it
  (`git switch -c fix && git push -u origin fix`). A line that commits before it
  pushes to a new branch asks, because its commits don't exist yet when it is
  checked: commit first, then push in a command of its own.
  When it finds something, can't run, or there are more than 50 outgoing
  commits, the approval card asks and shows what it found. Any other rule that
  matches the push still applies.
- `askEveryTime` on an ask rule requires a fresh approval card on every
  matching call instead of letting an earlier approval cover identical calls
  for the rest of the turn.

**A cleanup you asked for** outside those folders goes through one card. The agent
writes the full paths to a file, one per line (at most 500), and runs
`cantrip delete --list FILE`, which checks them and prints the command that
deletes. That command always asks, also with **Act on my behalf** on: the card
shows every path with its size (a list too long for the Watch is answered on iPhone or Mac), and a yes removes exactly those, once. If the list
changes after the card, nothing is removed. `~/Library/Logs/Cantrip.log` records
each removal. System folders, whole volumes and home folders can't be listed.

The built-in message rule (`outbound-messages`) finds commands by name, so Cantrip
also reads what they do: an AppleScript that only reads from an app (`return (count
of accounts)`) and a program called Mail that isn't the Unix mail sender run without
asking. Anything that sends, clicks, types or can't be read whole still asks every
time. This applies to the copy of the rule in an existing policy file too.

`projects` holds per-folder overrides (extra rules, and Mac-wide rules turned
off there) in the same file, so nothing is written into your repositories. A
new Mac starts with: deny administrator commands, deny deletes outside the
tab's folder, project and temporary folders, deny creating, cloning, erasing
or deleting simulators (lease one with `cantrip sim acquire`), and ask before
publishing releases, changing production data, and sending messages, email or
posts.

The first time it runs, Cantrip imports each CLI's own rules (Claude Code's
`permissions`, Copilot's remembered approvals, Codex's rules files), after
copying each file to `~/Library/Application Support/Cantrip/policy-backups`,
so nothing that ran without a prompt starts asking. Settings lists imported
allow rules that a stricter rule overrides; the stricter rule wins until you
narrow or turn it off. Cantrip also writes the policy's deny rules back into
each CLI for Terminal use: Claude Code's `permissions.deny` and
`~/.codex/rules/cantrip.rules` get the rules they can express, and Copilot
(`~/.copilot/hooks/cantrip-policy.json`) and Antigravity (its existing hook)
ask Cantrip's app for deny rules, allowing the call if Cantrip can't answer.
Turn **Check every tab against the policy** off to go back to each backend's
own rules; Cantrip Home and child tabs keep Home's rules either way.

## Decide where Home requests run (Privacy Gate)

Before a Cantrip Home chat message or a scheduled Home task goes to a model, the
Privacy Gate decides where it should run:

- **Local**: on your own model server. Home chat uses Private Local (no tools);
  a scheduled task uses the Local Model backend pointed at the same server, with
  tools. A local Home chat message gets a short, fixed system prompt with Home's
  block rules (tasks, records, handoffs), then only what the message needs: the
  task index, workspaces it mentions, open tabs (one line each), core memory and
  matched notes, within 8,000 tokens (less when Private Local's context window
  is small). Earlier turns, workspace records, notes and tabs are shortened first,
  core memory last. A local task run stays within the model's context window
  minus 4,096 tokens for the reply: older tool output is left out first, and the
  run stops rather than overflow. Nothing on the cloud route changes.
- **Cloud**: on the backend chosen in Settings.
- **Ask first**: personal details that could be hidden. Until hiding exists,
  enforce mode asks before sending: **Run locally**, **Send to cloud without
  private tools** or **Don't send**.

It runs in **Observe** mode by default: it records what it would do and shows it
as a small badge under each Home request (**Would run locally · secrets**), and
changes nothing. The run uses the same backend, prompt, MCP servers and tools,
with no approval cards and no wait; the decision is made beside the send. Switch
to **Enforce** in **Settings › Agent policy › Privacy Gate** (Mac, browser
Remote, iPhone and the Mac's Home window) when you're ready. Windows shows the badges.

How it decides, first match wins:

1. Home chat's or the task's own route: **Decide each time**, **Always local**,
   **Always cloud, without private tools** or **Always cloud, with private
   tools** (as before the gate, for runs that need your own data sources).
2. Fixed rules, in about 10–40 ms: `secrets` (credentials anywhere in the
   message) → local; `private-sources` (the request asks about mail, messages,
   calendar, contacts, finances, documents, passwords or forms, or carries a Mail
   or Messages attachment) → local; `personal-details` (Social Security, card or
   account numbers in the request, earlier turns or retrieved memory) → ask
   first; `personal-hints` (email addresses, phone numbers, street addresses,
   people's names or your `privateTerms`, in the request only) → the classifier
   decides; `code` (work in a git repository) → cloud. The always-loaded core
   memory is left out: it goes with every message on every backend, so it would
   flag everything. Home's own data (tab titles, tasks, workspace records,
   handoffs) is full of names and private terms, so they're recorded there but
   never decide. Your own names don't count as a person's name: list them in
   `ownerNames` (such as `["Pat Example"]`, which also covers "Pat"). A rule with
   `askClassifier` hands the request to the classifier instead of deciding; its
   `route` applies only when there's no classifier. A policy file that saved the
   earlier single `personal-details` rule (which also covered names, contact
   details and private terms anywhere) is read as these two rules.
3. The classifier, for requests no rule decides: a model on your own server
   (by default Private Local's server and model) reads the request three times
   with the options in a different order, and Cantrip averages the answers. On
   Splash it asks the three orders side by side, one `POST /v1/judgments` each;
   on oMLX all three go in one `POST /v1/decisions`. Cantrip tries the API the
   server answered with last and switches to the other when the server says it
   doesn't have it, so swapping servers needs no setting. In Home chat it also reads your earlier
   messages and the first 300 characters of the latest reply, up to 900
   characters in all (`chatInputCharacters`), because the server reads every new
   character before it answers and whole replies took it past 2.5 s. A
   scheduled task's request goes with its latest earlier turn, up to 3,000
   characters (`maxInputCharacters`). Rules still check the whole earlier turns.
   It says cloud only when
   it's at least 75% sure (`cloudMinProbability`); otherwise local, or ask first
   when it isn't sure, never the cloud.
   Its instructions say coding, writing, general knowledge, questions about the
   assistant itself and routine work on your computer aren't private; requests
   about your messages, health, money, accounts, family or other people are. After
   changing the classifier's model, try a few requests you know with
   `cantrip privacy test "<text>"`: models differ in how sure they are. It
   waits at most 2.5 s (10 s for a scheduled task, whose long saved prompt takes
   a few seconds to read the first time; `taskTimeoutMs`) and never falls back to
   the cloud: Home chat asks, and a
   scheduled task waits for the classifier (checking every minute, up to 4 hours)
   in enforce mode. The classifier must be on this Mac, your network or your
   tailnet, over HTTPS unless on this Mac, and never Cantrip's own model API;
   redirects are refused.

Once a Home chat request is routed local, the next three turns stay local too,
because earlier turns go along with each new message. In enforce mode, cloud
runs lose the `personal`, `homelab`, `bitwarden` and `forms` MCP servers and
can't read `~/Cantrip Memory`, Messages or Mail (unless their route keeps
private tools).

Settings live in the policy file's `privacyGate` section (a file without it gets
the defaults: on, observing). Each decision is logged in
`~/.cache/Cantrip/privacy/decisions.jsonl` on the Mac (readable only by you):
the route, the rule or the classifier's probabilities, what matched (kinds and
counts, never values), timings, how many characters the classifier read, and
what enforce mode would do. Prompt text is
never logged; in observe mode it goes only to your classifier.

**Content-aware routing for scheduled tasks (observe only).** Today a task
routes by the tools it *can* use: any task with the `personal` or `homelab`
server goes local. Beside that route, Cantrip also logs where the task could go
if its content decided, without changing how it runs:

1. Before the run, the private sources the task needs (mail, messages,
   calendar, contacts, finance, documents, home, passwords) come from its prompt
   and the tools its last five runs actually used (kept as tool names in
   `privacy/task-tools.json`). None: cloud. Passwords: local. Mail or messages:
   hybrid. Others: cloud with personal details masked. The decision's log line
   gets `contentRoute`, `contentSources` and `contentBasis`.
2. During the run, each private tool result (by tool, or a shell command or file
   that reads Mail, Messages, Calendar, Contacts or `bw`; in a task that needs
   anything private, other shell and file output too) is judged on your local
   model through `POST /v1/judgments` at background priority: **pass** (not
   personal), **redact** (mask names, emails, phone numbers, account numbers),
   **extract** (turn it into a few short facts locally) or **keep local**.
   Bitwarden results are always keep local and never sent to the judge.
3. When the run ends, one `homeTaskContent` line records the gate's route, the
   content-aware route (from the judged results; a run whose results were all
   public is cloud, and one with no results keeps the step-1 route), results per
   label with their characters, and how many
   characters a cloud model would see (public and passed results whole, masked
   ones about the same, extracted ones as facts, `factRatio` of their size).

`cantrip privacy report` adds a per-task section comparing the two routes.
`privacyGate.contentRouting` holds `observe` (on), `maxResultsPerRun` (150),
`judgeCharacters` (3,000), `factRatio` and extra `privatePaths`
(`{"my-mail-export.py": "mail"}`). It needs a server with `/v1/judgments`
(Splash); results it can't judge are counted as unchecked.

### Shadow-test scheduled tasks on the local model

To see whether a scheduled task could run fully locally, list it in
`~/.cache/Cantrip/local-tools-shadow/config.json`:

```json
{"tasks": ["<task id>"], "until": "2026-12-01T06:00:00Z",
 "servers": ["personal", "homelab"], "waitForTasks": [], "afterRun": []}
```

After each successful real run of a listed task (until `until`), Cantrip runs the
same task again on your Private Local model (an OpenAI-compatible server on
this Mac, your LAN or tailnet), one shadow run at a time:

- It gets the same task message, Home instructions and run note, built from
  the task as it was **before** the real run.
- It may use only the read-only tools of the listed MCP servers (taken from
  `mcpConfigPath`, `~/.copilot/mcp-config.json` by default). It never gets
  Bitwarden, the shell or any tool whose name can change something. A refused
  call is counted.
- Every Home block it writes is saved and **never applied**. It shows no cards,
  sends no notifications, writes nothing to memory and adds nothing to Home.
- Each run gets a private folder under `private/` (mode 0700) holding:
  - `before.json` and `after.json`: the task's records before and after the real run;
  - `blocks.jsonl`: the shadow run's blocks;
  - `reply.txt` and `real-reply.txt`: the shadow run's reply and the real run's summary;
  - `checksums.json`: the real records' checksums, plus their checksum again after
    the shadow run, which must match;
  - `run.json`: model, server, steps, tool calls by name, refusals, blocks,
    tokens and time.
- `afterRun` runs a local command with the folder as its last argument (for
  scoring).
- Requests carry `priority` (`background`, so Splash serves Home chat and the
  Privacy Gate first; set `""` for servers that reject unknown fields).
- Shadow runs wait while the tasks in `waitForTasks` run, stop after
  `maxSteps` tool rounds (40) or 40 minutes, and keep each tool result to
  `resultCharacters` (12,000) within `contextBudgetTokens` (56,000).
- A real run that spans a Cantrip restart is not shadowed.

Tuning settings (all optional, shadow runs only):

- `instructions`: extra system instructions; `temperature`; `reasoningEffort`
  (sent as `reasoning_effort`, which turns thinking on for Splash).
- `recordsTool`: offers `home_records`, which reads the task's saved records from
  the run's snapshot (every field and the full ID; filter by ID prefix, or by
  words with the best matches first; paged). Real runs print records with a command the shadow run can't use.
- `validateRecords`: checks the run's record changes as saving them would (unknown
  or shortened IDs, fields not in the workspace, empty blocks, resends of
  unchanged values) and sends the problems back once. Only the corrected blocks
  are kept.
- `guards`: refuses repeated identical tool calls (pointing back to the earlier
  result), tells the model when 10 tool steps are left, and treats a new record
  that repeats an existing one (same title field) as a problem to correct.
- `memoryTools`: offers `memory_read` and `memory_search` over the memory vault's
  notes (read-only, not the session logs), since real runs read a task's
  procedure note with the shell.
- `keepTranscript` (on): saves the first request (`request.json`) and every tool
  call with its full result (`tools.jsonl`) in the run's private folder, so the
  run can be replayed offline with other settings. These hold raw personal data;
  Cantrip deletes them a day after `until`.

### Review a week of observe data

1. Run `cantrip privacy report` (or `--days 14`). It summarizes the routes, what
   enforce mode would change, why (each rule, the classifier, your routes),
   which detectors fired and where, each task's outcome, and the classifier's
   speed and failures.
2. Look at **What enforce mode does with them**. Every run listed as *run
   locally*, *ask first* or *cloud without private tools* would change. If
   Home chat or a daily task depends on cloud models with your private tools
   (bills, follow-ups, briefings), give it **Always cloud, with private tools**
   before enforcing.
3. Check **Why**. A rule that fires on most requests asks too often: turn it
   off, narrow its `scope`, move it to local, or set `askClassifier`. **Detector
   hits** show which part of the message matched (`@request`, `@earlier`,
   `@memory`, `@context`); hits in `@context` are Home's own data.
   To see how a request would be routed without sending it, run
   `cantrip privacy test "<text>"` (add `--task <id>` for a scheduled task, which
   without text uses its saved prompt, or `--earlier "<text>"` for an earlier
   turn). It prints the route, the rule or hint, the hits and the classifier's
   probabilities (also when a rule decided), and logs nothing.
4. Check the classifier line: a 95th percentile near 2.5 s or many unanswered
   calls means requests would wait or ask. Answers just under the cloud
   threshold are listed; raise or lower `cloudMinProbability` to match.
5. Use **Test Connection** in Settings, then switch to **Enforce**. The badges
   change from *Would…* to what happened.

## Choose automatic context

Open Settings and review these switches before asking about sensitive work:

| Setting | Fresh-install default | What it does |
|---|---|---|
| Memory vault | On | Adds core notes and relevant saved context |
| Search memory with a local index | Off | Picks that saved context with a full-text index on this Mac instead of counting words |
| Search my documents' contents as context | On | Adds matching excerpts from Spotlight-indexed documents |
| Share my calendar as context | On | Adds available calendar context for the next 48 hours |
| Share my location as context | On | Adds available location context |
| Screen context (toolbar) | Off | Adds screenshots of your displays to supported backend requests |
| Remote control daemon | Off | Allows authenticated remote session control |
| Act on my behalf | Off | Grants unattended agent actions |

Paired devices have their own **Share location** setting, off by default: while
it's on, each message from that device carries its approximate location (about
1 km unless Precise) for that one prompt. While it's off, only weather and local
time use the Mac's location (and the reply says so); for anything near you the model
asks where you are. A device's location is never saved to memory,
the conversation, the run journal or Cantrip's log; a reply made with it may name the
city, and Uber Eats keeps the last delivery location in the agent browser's cookie. See
[Use the device's location](remote-control.md#use-the-devices-location).

Weather cards come from Open-Meteo, which receives only the forecast's
coordinates rounded to about 1 km, with no cookies or account. A card saved with
its reply keeps the place name it shows (such as "Seattle, WA") and whose
location it was, never coordinates. See
[Weather cards](remote-control.md#weather-cards).

Calendar, location, and screen access also depend on macOS permission.
Turning off automatic context prevents that automatic inclusion on later
prompts; it does not erase data already sent or stop an authorized agent from
reading data through a tool.

## Grant only the macOS permissions you need

Open **System Settings > Privacy & Security**. Names vary slightly by macOS
version; enable Cantrip only for a feature you intend to use.

| Permission | Needed for | If it is unavailable |
|---|---|---|
| Microphone and Speech Recognition | Voice input | Use typed questions |
| Accessibility | Selected-text capture and some UI interactions | Copy/paste text manually |
| Screen Recording / Screen & System Audio Recording | Screen context and screenshot-based guidance | Attach a cropped screenshot yourself |
| Automation, including Calendar | Reading calendar context or controlling another app | Decline and use that app manually |
| Location Services | Location-aware context | Enter a location in the prompt |
| Full Disk Access | Some protected files, such as Messages history | Leave off unless that task needs it |
| Contacts | Daily Briefing senders, and contact names in Cantrip Agent's [dictation vocabulary](remote-control.md#dictation-vocabulary-for-cantrip-agent) (which also reads Messages and call history only if Full Disk Access is already on) | Phone numbers and email addresses appear without names |
| Local Network, when requested | Discovering/connecting to a LAN Cantrip host | Check the remote setup and network permissions |

Trigger the feature first if Cantrip has not appeared in a permission list.
Quit and reopen Cantrip when macOS says a change requires it. General text
chat does not require every permission in the table.

## Use private mode

1. Open a **new local session** with **Command+T**.
2. Click the **eye-slash** button before entering sensitive content.
3. Confirm the button/panel turns purple and the tooltip says private mode
   is on.
4. Keep the session private for the rest of that conversation.

Private mode suppresses Cantrip's session transcript/run-journal persistence
and memory-session logging, and instructs the agent to treat memory as
read-only. Private sessions are not exposed to Remote clients.

**Private mode is not an anonymity, no-network, or zero-disk guarantee.**
It does not turn off all automatic context, prevent provider/CLI logs, erase
previous disclosures, or stop file writes by tools. Image/screenshot caches,
existing memory, diagnostic logs, and settings are separate from conversation
history. Memory write restrictions given to an agent are instructions, not a
filesystem sandbox.

If you do not want saved memory included, also turn off **Memory vault**.
Review the other context toggles too. Only a model server you control avoids
sending the model request to a cloud provider; plugins and tools can still use
the network.

## Read or edit your memory

1. Open Settings and find **Memory vault folder** while **Memory vault** is on.
2. Open that folder in Finder or Obsidian. The default is
   `~/Cantrip Memory`.
3. Edit the relevant Markdown file and save it.

| File or folder | Purpose |
|---|---|
| `MEMORY.md` | Environment and conventions; target cap 2,200 characters |
| `USER.md` | Preferences and facts about you; target cap 1,375 characters |
| Other `.md` notes | Procedures and reference material |
| `sessions/` | Saved daily conversation logs (including completed direct Dual-Brain voice turns when memory is on and the target session is not private) |

When **Memory vault** is on and the target Home or Familiar session is not
private, Dual-Brain full-duplex voice loads `MEMORY.md` and `USER.md` (plus a
compact notes index) as read-only background context, lets the fast voice brain
read saved notes and daily session logs inside the vault directly, and hands off
memory edits to Cantrip Home.

Keep the two core files concise; consolidate old entries rather than
continually appending. Detailed instructions belong in separate notes.
The caps are consolidation targets, not a reason to assume excess text is
never transmitted.

To stop using the vault, turn **Memory vault** off. This does not delete it.
Back up notes before manually removing or rewriting them.

## Search memory with a local index

Each message gets up to three **RETRIEVED** snippets from your notes and session
logs, about 2,400 characters in all. By default Cantrip picks them by counting
how often the message's words appear in each file, so a long file can win just
by being long, and a pasted log that repeats a word can be picked again and
again. To limit that, word counting only looks at your notes and the 14 newest
session logs, and never at `archive/`.

Either way, a follow-up that doesn't name its subject ("will that make it
faster?") is searched with the exchange before it: up to 12 of that exchange's
most frequent words are added at half the weight of your message's own words.
With the index on, a snippet that matches both also gets a boost. Your message still decides, so a
new subject finds its own notes. Only conversation text is used, never the
memory, snippets, cards, links or file paths Cantrip and agents add, and the
snippet budget stays the same.

Turn on **Search memory with a local index** (under **Memory vault**, in
Settings › Memory on every client) to pick them with a full-text index instead:

- **What's indexed:** your notes, every `sessions/` log and everything under
  `archive/` (older note history), split into chunks by heading and paragraph.
  Size no longer decides the ranking, so all of it can be searched. `MEMORY.md`
  and `USER.md` are always loaded anyway, so they're left out. So are fenced
  code blocks, timestamped log lines, lines repeated three or more times in a
  file, and long unbroken strings such as hashes. A chunk that's already in the
  same file is indexed once.
- **How snippets are ranked:** SQLite's BM25 ranking with English stemming
  ("restarting" matches "restart"), so the chunk that best fits the message wins
  regardless of file size. Recent session entries get a boost that halves every
  7 days. Curated notes beat a session entry of equal relevance once it's more than
  about 9 days old, and archived history ranks just below current notes.
  You get at most one chunk per file, and a near-copy of a chunk already chosen
  is skipped. Each snippet names its file's path in the vault (such as
  `archive/deploy-history.md`) so the agent can open the source. The budget is
  the same as without the index, so prompts don't grow.
- **Where it lives:** `~/Library/Application Support/Cantrip/memory-index.sqlite`,
  owner-only and outside the vault. The Markdown files stay the source of truth.
  The index is derived from them, built in the background when you turn it on,
  and kept current before each message by re-reading only files whose date or
  size changed. A message you delete from a tab leaves the index right away.
- **Turning it off** deletes the index. If the index can't be opened or read,
  Cantrip deletes it, uses word counting for 10 minutes, then rebuilds it.

It runs entirely on the Mac, using the SQLite that ships with macOS. It makes no
network calls and never stores your messages: it only holds text from the vault.
The index is updated even in private mode, but only with vault text.

## Keep memory in one place

Cantrip Memory is the only durable memory. The CLIs' own memories stay off in every
tab, child tab, Home task and helper call Cantrip starts, so a fact never lands in a
store that skips these rules or that only one backend reads:

| Backend | Its own memory | How Cantrip keeps it off |
|---|---|---|
| Claude Code | Auto-memory under `~/.claude/projects/*/memory` | `CLAUDE_CODE_DISABLE_AUTO_MEMORY=1` for every process Cantrip starts |
| Copilot | Copilot Memory, kept by GitHub | Each session starts with `memory: { enabled: false }`; `copilot -p` helper calls have it off by default |
| Codex | Generated memories in `~/.codex` | `features.memories`, `memories.generate_memories` and `memories.use_memories` set to false at launch |
| Antigravity | No setting or command turns memory on or off | None needed: no conversation has used a memory step, and facts don't carry between conversations |

For the same behaviour when you run a CLI in Terminal, set `autoMemoryEnabled` and
`autoDreamEnabled` to `false` in `~/.claude/settings.json`, add `[features] memories = false`
and `[memories] generate_memories = false` and `use_memories = false` to
`~/.codex/config.toml`, and turn off Copilot Memory in your GitHub Copilot settings.

## Background memory upkeep

While **Memory vault** is on, Cantrip tidies the vault about once a day in the
background. A headless agent reads the last three days of `sessions/` logs,
updates `MEMORY.md` and `USER.md` within their caps, merges overlapping notes,
and deletes session logs older than 30 days.

- **Which agent:** Claude Code with its Haiku model. If the Claude Code CLI is
  missing, can't sign in, or can't run on its plan (its subscription can't be
  used, for example a past-due payment, or a usage or billing limit), the
  GitHub Copilot CLI runs it instead, with the newest Haiku model it offers.
  The log names the agent that succeeded (`consolidator: succeeded via
  Copilot`). Any other failure isn't retried on another agent, because the
  first one may already have edited notes.
- **Permissions:** the same for both. With **Allow actions** on, the agent
  can use any tool. Otherwise it can only edit files: no commands, so old
  session logs stay until you allow actions.
- **When:** a check runs 15 seconds after launch and every 15 minutes after
  that. A run is due 20 hours after the last successful one. A failed run
  doesn't count. It retries after 30 minutes, and the wait doubles after each
  further failure, up to 12 hours. A run still going after 30 minutes is
  stopped and counted as a failure.
- **Failures:** Cantrip Home's **Tasks** shows a warning with the error and
  the next retry until a run succeeds. Each attempt is also logged in
  `Cantrip.log` as a `consolidator:` line. Claude Code's notices about
  permission rules whose meaning changed (*Permission allow rule "Write(\*)"
  lets Write run without asking only in the working directories…*) aren't
  errors, so they're left out of the warning, the log and the run's summary.

## Hand secrets to scripts, jobs and MCP servers

Cantrip can broker the API keys, tokens and passwords your scripts use, so
they don't sit in plain files and never pass through a model.

- **Bitwarden is the source of truth.** Keep each secret as an item in one
  Bitwarden folder, **Cantrip Secrets**: a secure note whose custom fields are
  environment variables (hidden fields for secrets, text fields for addresses
  and user names), or whose note text is a file such as a key or a service
  account JSON. Binary files are stored as base64 text with a
  `cantrip-encoding` field set to `base64`. Attachments and Sends aren't used.
- **The macOS Keychain is the runtime copy.** **Settings > Secrets > Unlock &
  Sync**, `cantrip secret sync`, or **Secrets** in a paired device's tab menu
  opens a Bitwarden password dialog on the Mac. Cantrip unlocks the vault with
  it, copies the folder into the Keychain, and locks the vault again. The
  password and the session key are never stored. Scheduled jobs keep working
  while the vault is locked. The Bitwarden CLI (`bw`) must be installed and
  logged in once (`bw login`).
- **Commands get values by name:**

  ```sh
  cantrip secret list                                # names and field names only
  cantrip secret run example -- ./sync.sh            # every field of "example" as variables
  cantrip secret run TOKEN=example.API_TOKEN -- sh -c 'curl -H "Authorization: Bearer $TOKEN" https://service.example/api'
  cantrip secret run --file KEY_FILE=example-key -- ./sign.sh   # key at the path in $KEY_FILE
  cantrip secret run --env-file ENV=example -- bash -c '. "$ENV"; ./job.sh'
  ```

  `--file` hands over a pipe that can be read once; add `--temp-files` for a
  tool that reads its file twice. `--env-file` is always a private file, since
  the macOS shell can't source a pipe. Both are deleted when the command exits.
  `secret run` reads the Keychain itself, so it works while Cantrip restarts,
  and it masks every secret value in the command's output as
  `[secret:NAME.FIELD]`.
- **LaunchAgents and MCP servers** use the same wrapper: put
  `cantrip secret run NAME -- ` in front of the job's or server's command.
- **Moving existing files in:** `cantrip secret import FOLDER` previews which
  item each file becomes (names only). `--apply` creates the items through
  `bw`, syncs, and compares every file with the Keychain copy by hash;
  `cantrip secret verify FOLDER` repeats that comparison. Certificates, signing
  requests and provisioning profiles aren't secret and stay files.
- **Values stay out of logs and clients:** Cantrip masks the values in its own
  log and run journals. Settings, the browser Remote and `cantrip secret list`
  show only names, field names and the last sync. Cantrip Home can't read
  Cantrip's Keychain items with `security`.

## Know where data lives

| Location | Contents |
|---|---|
| Configured memory folder | Core notes, procedures, and memory session logs |
| `~/.cache/Cantrip/` | Session/cache artifacts, including local image captures |
| `~/.cache/Cantrip/runs/` | Durable journals for non-private runs |
| `~/.cache/Cantrip/remote-attachments/` | Retained images uploaded by Remote clients |
| `~/.cache/Cantrip/session-output-folders.json` | Which Copilot CLI session folders each tab used |
| `~/.cache/Cantrip/storage-upkeep.log` | Session folders, worktrees and temporary folders the daily cleanup removed ([Free up disk space](updating-and-troubleshooting.md#free-up-disk-space)) |
| `~/Library/Logs/Cantrip.log` | Diagnostic log; past 10 MB it moves to `Cantrip.log.1`, keeping three older logs (`.1` to `.3`) |
| `~/.cache/Cantrip/secrets/index.json` | Names of the brokered secrets and their fields, and the last sync (never values) |
| macOS Keychain | Remote host/client pairing credentials, MCP sign-ins, and the copy of the Bitwarden **Cantrip Secrets** folder |

To remove one exchange from all of these (and from the backend's transcripts),
use **Delete Message…** ([Sessions](sessions-and-council.md#delete-a-message)).
Closing a tab or disabling Remote does not delete all of this data. Removing
images can break queued/resumed tasks and historical image references. Review
specific files before deleting them; do not broadly clear the cache while
work is active.
