[User Guide](README.md) / Cantrip Home

# Cantrip Home

Cantrip Home is an optional, permanent session that runs your Mac from one
conversation. It powers the focused **Chat / Tasks / Artifacts** mode in
[Cantrip Agent](../Clients/CantripIOS/) (iPhone/iPad) and
the Mac's [Home window](../Clients/CantripGatewayMac/), and is
the pinned first tab in the browser remote. It stays hidden from the ordinary
Mac and Remote tab lists.

Enable it under **Mac Settings > Remote control**. Home uses the same backend,
per-session model controls, tools, attachments, input requests and history as
[Cantrip Remote](remote-control.md). Cantrip must remain running for scheduled
work.

## Personal mascot

A paired Mac can supply private artwork for the animated Home mascot. It is not
included in the app, source repository, or releases. Clients use it by default
when that Mac supplies it; **Settings > Appearance > Mascot** can turn it off,
and choosing a built-in look returns to that look. Names remain device-local.

On the host, create `~/Library/Application Support/Cantrip/PrivateMascot/` with
`portrait.png` (open eyes), `blink.png` (the same pose with closed eyes), and
`manifest.json`:

```json
{"version":1,"sparkX":0.8,"sparkY":0.6}
```

Both frames must be square PNGs of the same dimensions, no larger than 1024 by
1024 pixels or 2 MB each. Transparent backgrounds work best. `sparkX` and
`sparkY` locate the wand tip or other sparkle in normalized 0-to-1 coordinates.
Only install artwork you are entitled to use. Keep the directory private
(`0700`, files `0600`); do not place it inside a source checkout.

Paired clients fetch the pack through the authenticated API and keep it only in
memory, clearing it when switching Macs or when the host removes the manifest.
Replacing a file changes the advertised revision without restarting the host.
Breathing, blinks, state-driven sparkles and completion hops stop for Reduce
Motion and inactive views; native clients also stop for Low Power Mode. Invalid
packs show an error in mascot settings and use the built-in look until repaired.

## Answer in Home or hand off to a project tab

Home decides from each message's intent: references, questions and status
checks about a project are answered in Home, while requests to change a project
are handed to the open tab that owns it as a nested task. Home matches tabs by
meaning, using each tab's title, the repositories its conversation works in and
its latest requests, and a busy tab queues the handoff instead of being
interrupted.

Home shows one card per handoff. It starts under Home's reply with the tab's
live status. When the tab needs the user's answer, finishes, fails or is
stopped, Cantrip posts the handoff's result card into Home's chat and the
earlier card is hidden. The result card shows the tab's question, outcome or
error and a link to the tab (Cantrip Agent, the Mac's Home window and the browser
remote). Later states, including working again after an answer, update that
card in place. It never interrupts a Home reply, and its tab text is shown as
data that Home's model never reads back as its own words.

A handoff whose run failed keeps following its tab for three days. When the work is
taken up again there (**Continue** on the failed run, your next message in the
tab right after it, or Cantrip resuming the run after a relaunch), the same
handoff and the same card go back to **Working in tab**, and then show the
resumed run's real outcome: done, checked against Done when like a first run, or
failed again. The earlier failure stays as a history line on the card
(*Failed 1:05 PM · resumed 1:20 PM*), in Home's own list of recent handoffs and
in `cantrip handoffs` (`runHistory`), never as the current status. A message
that was already queued behind the failed run, another handoff, a command or
one of Cantrip's notices doesn't count as a resume, and a failure nobody resumes
stays **Failed in tab**. Continue on an older failed run, after the tab has
already moved on to other work, starts a new run the handoff doesn't follow.

A turn that was only cut isn't graded. When Cantrip quits or restarts mid-turn, or a
wait the turn ended on is over but hasn't woken the tab yet, the handoff stays
**Working in tab** until the tab has gone on and really ended. A handoff an older version
graded in such a moment opens again by itself within three days, once, with
*Interrupted … · resumed …* on its card. One that really ended keeps its result.

A queued handoff you start in a child tab (**Run in Child Tab**, or auto-fork)
keeps being tracked there: its card shows it working in the child tab, and
the result card reports the child's reply, checked against Done when like any
handoff. The result card's last line then follows the child's branch: waiting
to merge, merged, a merge conflict or no code changes. A missed Done when in a
child tab is reported rather than sent back, because its branch may already be
merging. A child tab with nothing to merge stays open until its handoff is
met, for up to 72 hours, so the work can continue there. A child that's discarded or closed before it finishes says so on the
card, and **Run in this tab instead** puts the handoff back in the parent's
queue with its request. Only removing the queued message itself reads as
stopped. A handoff to a busy tab starts in a child tab on its own (auto-fork)
when its plan rates it independent and a slot is free, even after a relaunch;
otherwise it waits in the queue with the reason on its row. A queued handoff
doesn't need the tab to go idle: at the tab's next pause, when its turn's own
work is done and only background tasks such as watchers remain, it joins that
turn as a new request (see
[Handoffs at a pause](sessions-and-council.md#handoffs-at-a-pause)). Home sets
`dependsOn` in the brief only for a real dependency (it needs another item in
that tab finished first); the prompt then carries *Depends on: …* and the
handoff runs in order instead, once the one it names (by handoff ID or exact title)
is *done*, not merely finished. One that ended with unmet items, an unconfirmed
result, a decision only you can make, a failure or a stop holds it: its row says why
(*Held: “Phase 3” waits for you: …*), clients show the queue as waiting, and other queued
work goes round it. It starts by itself when a later check finds the first one met, and
**Send now** starts it anyway. An install or a later run that only has to
prove finished work, a `provedLater` item, and a check that couldn't run hold nothing.
The same rule decides `onComplete` follow-ups (one with `"onlyOnSuccess": false` still
fires as soon as the handoff ends) and a goal's milestone that waits for a handoff.
A held follow-up in a child tab goes back to the parent's queue, so the
child can land. A handoff that depends on work already running
in a child tab joins that child's queue, and its card follows it there. See
[Child tabs](sessions-and-council.md#child-tabs).

Home can also start independent work in a child tab of a busy tab right away,
instead of leaving it to auto-fork or your tap:

- **In the handoff:** `"childTab": true` in the `cantrip-delegate` block. If
  the tab is busy, Cantrip queues the handoff and moves it into a new child tab
  at once, with the same checks as **Run in Child Tab**: the child tab caps (3
  per tab and 4 in all by default), no private, Muse or Home tabs, no child tab
  of a child tab, and the request must still be queued. Unlike the button, a
  handoff with `dependsOn` is refused. Home's confirmation under its reply names
  the child tab and its ID (*Started … in a new child tab of **Cantrip**: “Fix
  lint” (ID)*), or says why the handoff stays queued (*Kept … queued in
  **Cantrip**, not in a child tab: This tab already has 3 child tabs
  running…*). A free tab runs the handoff itself, and the confirmation says so.
  The parent's current run is never interrupted or steered, and the child gets
  the same brief and its own worktree as with the button.
- **For a handoff already queued:** `cantrip handoffs fork HANDOFF_ID` makes the
  same request. Home's list of recent handoffs shows the ID of each queued one,
  and its status says why it waits (the queue row's reason). The command waits
  up to 60 seconds (`--wait`) for the child tab to open and prints its ID, or
  exits 1 with the reason it stays queued (or that it isn't queued any more:
  it already runs in its tab or a child tab, or ended; nothing is changed
  then). Only Home and a terminal may run it; other tabs get an error.

Either way, the outcome is saved on the handoff (`childTabRequest` in the
remote API and `cantrip handoffs --json`), and the child tab's record says Home
asked for it (`startedBy: homeRequest`). A refused handoff is never dropped: it
stays in the queue and runs when the tab is free.

### Queue management and graceful restart

Cantrip Home (and paired clients) can inspect, edit, merge, and reorder queued
prompts and queued handoffs on any open non-private tab, and trigger a safe
graceful restart:

- **Inspect queues:** `cantrip queue list [TAB_ID] [--full] [--json]` lists each
  queued item's position, queue item ID, linked handoff ID/summary, and
  `Depends on:` metadata.
- **Edit in place:** `cantrip queue edit <TAB_ID> <ITEM_OR_HANDOFF_ID> --text "..." [--summary "..."]`
  (or `--stdin`) updates the queued prompt in place while keeping its queue
  position and syncing its linked handoff record.
- **Merge related items:** `cantrip queue merge <TAB_ID> <ID1> <ID2> [...] [--text "..." | --stdin] [--summary "..."] [--clear-depends-on]`
  consolidates two or more queued prompts or handoffs into a single prompt at
  the earliest merged item's position, preserving Home handoff headers,
  `Depends on:` lines, and handoff lineage (`mergedFromIDs` / `mergedIntoID`).
- **Reorder durably:** `cantrip queue reorder <TAB_ID> --order <ID1,ID2,...>`
  (or `--move <ID> --to <1-based-pos>|--before <OTHER>|--after <OTHER>` or
  `--front <ID>`) writes a durable `queue_reordered` event to `RunJournal` so
  the exact order survives restarts.
- **Home protocol blocks:** Home can also perform queue edits/merges/reorders
  declaratively via a fenced `cantrip-queue` JSON block, and initiate a safe
  graceful restart via `cantrip restart [--when-idle | --now] [--reason "..."]`
  (plus `status` / `cancel`) or a fenced `cantrip-restart` JSON block.
- **Safety and resume-first recovery:** Hard blocks on abrupt kills (`kill`,
  `pkill`, `killall`, `launchctl`, `cantrip daemon stop/restart`) remain
  strictly enforced, and `cantrip restart` obeys `@cantrip-restart` quiet-window
  rules in `AgentPolicy`. Before restarting, Cantrip finishes Home's active
  reply, checkpoints every running tab's partial output, tool steps, and queue
  without firing spurious completion/failure callbacks, and flushes all
  `RunJournal`s. On startup, interrupted in-flight turns strictly resume where
  they left off before the tab dequeues any queued prompt or handoff.

### Open a new tab

Ask Home for a new tab ("make a tab for the new app under Apps", "do this in
a new tab") and it opens one with the name you asked for, filed under the
section you name and working in an existing folder if you give one. When
there's work to start, the new tab takes it as a handoff with its own card;
otherwise Home just opens the tab and says so. Home opens tabs only when you
ask, never switches the tab you're looking at, and hands work to an open tab
with the same name instead of opening a second one. Background runs and
scheduled tasks hand work to open tabs only.

When a handoff's brief has a "Done when:" line, Cantrip checks the tab's
finished work against it before posting the result. Name the expected behavior,
the check for each item, and what requires later authorization or deployment.
The tab reports `Evidence:` with each check and observed result before its
short outcome. The checker must quote supporting results from the scoped
replies; a successful build or process exit alone is not proof. Missing
evidence and observed failures have separate notes and history states
(`missingEvidence` and `failedCheck` in `cantrip handoffs --json`), while
older `notMet` entries stay unclassified. Invalid checks are unconfirmed.
An external blocker is not proof of an outcome unless the brief explicitly allows
that alternative. Work the tab can still do
goes back to it as a queued message, at most twice; the card is posted only
once the check passes or the send-backs run out. The card then says whether
Done when was met, and names what's still missing or what needs the user. If
the check can't run or isn't confident, the card says "Done when not
confirmed" instead of claiming the work is finished. When what's missing is out
of the tab's hands for now, the card says so instead of "not met": "Done when
waits for an install" (the change is built or staged and its proofs need it
installed), "waits for a scheduled run" or "waits for you"; nothing is sent
back for those.

Every quote the checker gives as evidence has to be in the replies word for word;
only formatting (backticks, bold, table bars, quote marks, dashes) may differ, so a
changed number or commit ID never counts. A verdict with a quote that isn't there is
asked for once more, naming that quote, at most once per check. So is one that says at
once that proof is missing and that it waits for an install, a later run or you: it has to
choose, and what the tab could still do itself counts as missing. A check that still
fails, or can't run at all, says nothing about the work: the card reads "Done
when not confirmed. The check itself failed…", the history entry is `checkFailed`, `cantrip handoffs
--json` has `doneWhenCheckFailed`, and telemetry counts it as "check failed" with
no acceptance, apart from handoffs whose proof is missing.

When every cloud router in the fallback order fails (all at their quotas), a model
on your own server grades instead, under the same evidence and approval rules, and
the card and history say so ("Graded by the local model … because every cloud
router failed"). Its "not met" is shown but never sent back to the tab, since a small
model misses finished work more often. It uses the server and model in the `doneWhenLocalURL` (an
OpenAI-compatible base URL ending in `/v1`) and `doneWhenLocalModel` defaults, or
Private Local's when those aren't set. The server must be on this Mac, the local
network or the tailnet, over HTTPS unless it's on this Mac; Cantrip's own API port
and cloud models are refused. If no local model answers either, the card says the
check didn't run and why.

A handoff can also name proofs that can only exist later, in the delegate
block's optional `provedLater` list: each has its text, a kind (`install`,
`schedule`, `user` or `time`) and an optional `checkAfter` ("+24h", or a date;
a day after the handoff finishes when left out, never sooner than five minutes
or later than 30 days). The tab sees them in its brief under "Proved later (not
part of this check…)", ahead of "Done when:", and the check at the end of its
turn grades only the Done when items: a later proof is never counted as missing
and never sent back to the tab. The card then reads "Done now ✓ · waiting on an
install" (or "a scheduled run", "you", "time") with each later proof and when
Cantrip checks it. Each later proof gets one step in **Tasks → Upcoming**
("Checks a later proof of …"). When it's due Cantrip runs the check itself,
with no message to any tab: it reads the handoff's last reply and the replies
that came after it (in a child tab's case, its parent's too), grades just that
proof and updates the card in place. A proof that still isn't shown keeps
waiting and is looked at again after a later reply, at most three checks within
72 hours of the scheduled one; only an observed failure with quoted evidence
marks it failed. Cancelling the step in Upcoming leaves the proof waiting with
"Its scheduled check was cancelled." Specialist Agents don't take later proofs.

A finished handoff that isn't met, isn't confirmed or is waiting is checked
again when its tab finishes a later turn within 72 hours, such as the turn a
notifier starts once the install is live. That check reads the handoff's own
last reply and the tab's latest replies, leaving out other handoffs' runs in the
same tab, and updates the same card in place on every client: "Checked against
Done when: met after a later turn" when the proof arrived. Each handoff is
checked again at most three times, and only after a new reply, so it costs one
small model call per later turn. Handoffs checked by an older version of
Cantrip are never re-checked. A restart keeps the cards of handoffs still to be
re-checked, however many messages followed them in Home's chat. A child tab can't push or merge: Cantrip lands its
commits after its turn. So its handoff's first check waits until they land (the
card says *Done in its child tab. Checked against Done when once its commits land on
origin/main*) and reads that fact, which Cantrip finds itself with git (the child's
merge commit on its remote branch, or on the parent's branch for a local merge),
beside the child's replies. It doesn't wait for a merge that needs somebody (a
conflict, or merge checks to approve), for work with nothing to merge, or longer than 2 hours
(30 minutes for a background run's handoff): the check then reads what the child said,
and runs once more if the work lands later. A child with no repository of its own is
checked at the end of its turn, and once more when the commits its replies name
are on a repository's `origin` default branch. It is never sent back. The first check reads only the handoff's own
turn, so a request the tab took up right after it doesn't count as its result.
Each handoff asks the tab to end its final reply with an `Outcome:` block: a
sentence or two, then one proof line per Done when item. The checker reads that
block in full (up to 12,000 characters) wherever it is in the reply, and an
archived child tab's replies from its saved chat rather than its shortened record.
Of the rest it keeps the last three nonempty replies, sharing 9,000 characters
between them with priority for each ending. It also gets what the user typed in
the tab since the handoff arrived (only messages marked as typed where they came
in, without attachments, selections or picked choices). An approval or a change of
plan counts only when it's there: a reply that says the user approved grades not
met, and so does a verdict that relies on an approval the user didn't type. In long replies it can use up to a
third of each allowance to retain earlier `Evidence:` lines. It excludes replies tagged to
unrelated runs or threads. An archived single-request child's summary counts
as source material alongside its replies; a shared archive with no attributable
reply remains unconfirmed. A successful repair retains the original missing
evidence in the handoff's check history, and is not a first-pass success.

When a handoff resumes after making progress, it keeps the whole original
brief, including constraints and acceptance criteria. The work log reads only
the last 30 steps of the interrupted run chain. Consecutive identical successful
step labels show a count; they do not imply identical results. This never
skips an action, limits run length or changes when a task resumes.

When replies from different threads interleave (a background agent finishing
while you've moved on, or a handoff's result card), Home draws them like inline
replies in Messages: each reply from another thread quotes the prompt it
belongs to, joined to it by a curved line that runs on past the replies right
after it in the same thread, and that prompt says "N Replies".
Either opens the whole thread over the blurred chat, including each handoff's
work in its tab (its replies, questions and your answers there), named after
the tab. See
[Thread tags in Cantrip Home](remote-control.md#thread-tags-in-cantrip-home).

To answer what a tab or child tab is doing, or why it did something, Home reads
the tab's recent conversation itself (`tab read <tab ID>`, read-only) instead
of guessing or searching source code. Each open tab in Home's data carries its
ID, whose child tab it is, and its newest child tabs with their states. When
only the tab itself can answer, Home can ask it (`tab ask`): a temporary
read-only copy of the tab answers at once, even while the tab works, and is
deleted after, so the tab's history doesn't change; the reply comes back to
Home as an *Answer from …* card. Change work still goes through handoffs. Private, Private Local and
Home's own background conversations are never readable. See
[Look into other tabs](sessions-and-council.md#look-into-other-tabs).

To point Home at one tab yourself, type `@` and pick it from the list
([Mention a tab](sessions-and-council.md#mention-a-tab)). The tab's ID goes with
the message, so Home answers a question by reading or asking exactly that tab
and hands a change request to exactly that tab, instead of matching names.
Home never hands work to a child tab that isn't running.

## Tasks and schedules

Tasks can be one-time, interval, weekday or monthly automations, or structured
workspaces such as trackers. A one-time task removes itself after its run
succeeds, and its result stays in Background. A failed or stopped run, or a
one-time task with a workspace, keeps the task so it can be retried or its
records kept. A weekday task can run at several local times a
day in its own time zone, with DST handled. A monthly task runs at one or more
local times on a chosen day of the month (`"monthDay":15`) or on its last day
(`"monthDay":"last"`, for month-end work); a day a month doesn't have (29–31)
runs on that month's last day, so February runs on the 28th, or the 29th in a
leap year. Cantrip writes the summary for both, for example "Last day of every
month at 9:30 PM". After sleep or a quit, an overdue
task runs once rather than once per missed time, and a task never runs twice at
the same time. Touch and hold a task to drag it into a new order; the order is
saved on the Mac.

A task can list other tasks in `runsAfter` (for example a morning briefing that
reviews the trackers): it starts after their runs due at or before it finish,
or 30 minutes after its own time at the latest.

A tracker can be filled by your Muse: ask Home for one, approve its setup
message, and Muse's results arrive as checked records of its workspace. A task
that lists a feed in `museFeeds` gets that feed's new records on each run,
marked as untrusted data. [Muse feeds](muse.md#feeds-muses-results-as-records)

Home can also write a one-off request for your Muse when you ask it to. It
shows as a card with Send, Edit and Cancel, and nothing reaches Muse until you
tap Send; Muse's reply comes back to Home as data.
[Home writes, you tap Send](muse.md#home-writes-you-tap-send)

A task runs on Home's model unless it has its own `model` (and optionally
`effort`), set by asking Home, for example to move a simple tracker to a cheaper
model. The ID must be one the model picker offers for Home's backend (Copilot
or Claude Code, for example `sonnet`); `""` returns the task to Home's model. On
Claude Code, Home is given each ID with the CLI's name for it (`opus (Opus 5.5)`),
so asking for a model by name picks the right ID. A
model saved under the other backend falls back to Home's model, with a note.
On Claude Code, attended Home keeps its protocol in the `claude` process's
system prompt, as on Copilot, so each message carries only that turn's data. Home's effort and context window carry over when the task's model
supports them. If the model isn't available when a run starts, that run uses
Home's model and its summary says so. The Tasks screen shows a task's model, and
each run records the model it used.

Local maintenance can queue a change for an existing task by writing a JSON
file into `~/.cache/Cantrip/home/task-edits/`. It is applied once that task is
idle:

```json
{"version":1,"taskID":"…","schedule":{…}}
```

A month-end schedule, for example, is
`{"kind":"monthly","monthDay":"last","times":["21:30"],"timeZone":"America/Los_Angeles","summary":""}`.
tasks.json and the API write a monthly schedule as `"kind":"weekdays"` plus
`monthDay`, because Cantrip Agent and Gateway builds from before monthly
schedules reject kinds they don't know; they show its summary. Clients treat a
schedule with `monthDay` as monthly.

An edit can carry `schedule`, `"runsAfter":["…"]`,
`"runsAfterTimeoutMinutes":45`, `"model":"…"`, `"effort":"…"` and/or a
replacement workspace `"list":{…}`.
Schedule-only edits also work in `~/.cache/Cantrip/home/schedule-edits/`.

### Workspaces

Workspace tasks use a validated declarative schema for native list, detail and
edit screens; their records can be updated conversationally or through the
mobile UI. A workspace list can be grouped by a choice field
(`list.groupField`, optionally `list.groups`) into collapsible sections with
live record counts on Cantrip Agent, the Mac's Home window and the browser
remote's Tasks panel:

```json
"groups": [{"title":"In progress","values":["Interviewing",…],"collapsed":false}]
```

Records keep their saved order within each section, values no group lists fall
under Other, and each client remembers which sections the user collapsed.

### Workspace cards

A workspace can show up to four cards that Cantrip builds from its own records,
so every value on them is a record's (`workspace.cards`, set by asking Home):

- A **list** card sits above the record list, for example bills due in the
  next 7 days or this week's interviews:
  `{"kind":"list","title":"Due in the next 7 days","dateField":"due","withinDays":7,"includeOverdue":true,"filter":{"status":["Unpaid"]},"trailingField":"amount","limit":8}`.
  Rows are sorted by the date field, overdue first, with Overdue, Today and
  Tomorrow badges; an empty list says so.
- A record's detail can show one **weather** card for the place a text field
  names, limited to the event's days when it has dates
  (`{"kind":"weather","placeField":"city","dateField":"start","endDateField":"end"}`;
  before the 10-day forecast reaches the event it says when it opens), and one
  **map** card for a venue (`{"kind":"map","placeField":"venue","nearField":"city"}`).
  Clients ask for them with `GET /api/v1/home/tasks/<task>/records/<record>/cards`
  while the detail is open and again every `refreshAfter` seconds; the Mac
  caches forecasts for 10 minutes and maps for 12 hours.

The tasks snapshot carries each workspace's list cards in `workspaceCards`
(by task ID). Home edits only the cards by sending `id` and the complete
`cards` (`[]` removes them); a `task-edits/` file can carry `"cards":[…]` too.

### Views

Ask Home for a screen to keep, such as a dashboard across your trackers, a homelab status board
or a comparison table, and it saves a **view** under **Tasks → Views** on every client, pinned
first. Home writes only its layout as a hidden `cantrip-view` block; every value comes from a
binding Cantrip reads itself (records, a read-only tool, a task run's tool result, or rows checked
against a tool result in the same reply), and refreshing never involves a model. Buttons on a view
(open a link, run a task now, refresh, open a record, ask Home a question) run only after you
confirm them. See [Views](views.md) for the format, refresh rules, privacy and the API.

### Upcoming

Home and `tab list` label a wait's `--until` time as a monitoring deadline,
not a completion estimate. Cancelling a wait clears its deadline from the
remote session snapshot immediately. Check the job's result separately.

**Tasks → Upcoming** lists everything set to run later, on every client: Home tasks' next runs,
one-off steps a tab or Home scheduled, waits a tab left running (a laptop to wake, a deploy to
finish), this Mac's recurring background jobs (your LaunchAgents with a calendar or interval
schedule; CI runners, Apple's and Homebrew's are left out), and things Cantrip does itself later
(signing Muse back in each week, [muse.md](muse.md#staying-signed-in)). Each item says what it will do, when it
runs next and who set it up, grouped as **Next up**, **Waiting**, **Repeating** and **Paused**.

**Cancel** asks first and names what will stop. A one-off step is dropped, a wait is stopped, and a
Home task or Mac job is paused instead, with **Resume** to undo it: pausing a Mac job unloads and
disables it in launchd and never edits or removes its plist. Cantrip for Windows' read-only Home
window shows the list without these buttons.

Tabs and Home don't keep hidden timers. A step for later goes through Cantrip, which queues its
message in the tab that set it up when it's due. When a tab closes, its steps and running waits move: a
child tab's to its parent tab, any other tab's to Home, with a line that names the tab they come from:

```sh
cantrip schedule add --at 22:35 --title "Compare tonight's runs with last night's" -- "Run the report and post it to Home."
cantrip schedule add --at +2h --when-home-quiet --deadline 23:50 --title "…" -- "…"   # waits for Home's background runs
cantrip schedule wait --title "Waits for the laptop to wake, then installs the update" --until +48h -- /bin/bash waiter.sh
cantrip schedule wait --title "…" --pid 4321    # list a waiter that's already running
cantrip schedule describe com.example.nightly-sync --title "Sync the photo library"   # plain words for a Mac job
cantrip schedule list | cancel ID | resume ID
```

`--at` takes "22:35" (today, or tomorrow once past), "2026-11-20 08:00" or "+90m"/"+2h"/"+1d". A
wait Cantrip starts runs in its own session (a tab's runtime stopping when idle doesn't end it) with
its output in `~/.cache/Cantrip/home/waits/` and its exit status beside it. A waiter only has to exit
once what it waits for has happened: within 15 seconds Cantrip logs the end and queues a message in
the tab that started it (if that tab was closed, its parent tab or Home) with the exit status and the last lines of its
output. A waiter that schedules its own follow-up with `cantrip schedule add` isn't followed by that
message, a cancelled wait wakes nobody, and one still running five minutes past `--until` is
stopped and its tab told. A wait that ended while Cantrip wasn't running is reported at the next
launch. Cantrip.log has a line for each registration, end and delivery (`upcoming: …`).

A tab that's still in a turn when one of its waits ends doesn't get a queue of notices to work
through afterwards. Cantrip tags each notice it writes and applies these rules, using only that tag
(so the user's messages, handoffs, scheduled steps and child-tab results are never touched, even
when they read like a notice):

1. **Same title, newest wins.** A queued notice from an earlier wait with the same title is replaced
   by the new one, which lists when each earlier wait ended and where its output is.
2. **It joins the running turn.** When the turn's backend can take a message now, the notice joins
   the turn at its next step, or at a pause (which it wakes), after a note saying it may already be
   handled, instead of starting a turn of its own later. A question waiting for you, a turn still
   starting, a council or a backend without a live input channel leave it queued; a queued notice
   joins the turn at its next pause.
3. **Read means handled.** A queued notice is dropped once a tool step of the turn names the
   waiter's wait ID or its output or status file (`~/.cache/Cantrip/home/waits/…`).

Anything left still runs after the turn, as before. The log says which rule applied (`queue: … joins
the running turn`, `… folded into the newest`, `dropped the notice for wait …`).
Background jobs a tab's Copilot shell started without registering still show, by their script's
name and the tab that started them, so nothing runs out of sight. Every tab's instructions say to
use these commands rather than detached `sleep` scripts. Steps, waits and Mac job names are kept in
`~/.cache/Cantrip/home/upcoming.json` (0600).

`GET /api/v1/home/upcoming` answers `{items, revision}` (or `{"unchanged": true}` for
`?revision=` with the current one). Each item has `id`, `kind` (`task`, `step`, `wait`, `job`,
`macJob`, `reminder`), `title`, optional `detail`, optional `nextRunAt` (Unix seconds), `schedule` (text),
`owner`, optional `ownerTabID`, `state` (`scheduled`, `waiting`, `paused`), `group` (`next`,
`waiting`, `repeating`, `paused`; items come sorted), optional `cancelLabel` and `confirm` (the
question to ask), and `canResume`. `POST /api/v1/home/upcoming/cancel` or `/resume` with `{"id"}`
answers the new list with a `message` saying what happened.

## Calendar

`GET /api/v1/home/calendar` lists the Mac calendar's events from yesterday through the next eight days,
for Familiar's This week. It is read-only and answers `{access, items, revision}` (or
`{"unchanged": true}` for `?revision=` with the current one). `access` is `granted`, `notAsked` or
`off`; Cantrip never asks for Calendar access here, and without it there are no items. Each item has
`id`, `title`, `calendar`, `allDay`, an optional `location` (the place's first line; meeting links are
left out), and either `startDay` and `endDay` (plain dates, the last one included) for an all-day
event or `startAt` and `endAt` (Unix seconds). Canceled and declined events are left out, and an event
kept in two calendars is listed once. The calendar is read at most once a minute, and nothing from it
is saved. Only Familiar shows this list; Cantrip Agent, the web page and Windows have no week view.

## Tabs' background tasks

Background agents a tab starts (watchers such as `watch-testflight`, parallel
`side-` requests) keep running after its reply ends. The Background list's
**In tabs** section shows each tab that has one running, by name (which opens
the tab), with each task's card as the tab shows it: status, what it's doing
and its time, and **Stop**. Clients' tab lists mark those tabs ("2 in
background", or ⚙ 2 where the row is one line), and the **Background jobs**
row counts them with a line such as "3 in tabs". This is on Cantrip Agent
(iPhone and Duo), the Mac's Home window, Gateway for Windows, the browser Remote and
Cantrip for Windows' read-only Home window (which lists them without Stop).

`GET /api/v1/home/background` carries them as `tabTasks`: `[{tabID, tabTitle,
tasks}]` in tab order, each task in the same shape as a reply's `subagents`.
Each tab in `GET /api/v1/sessions` carries `backgroundTaskCount` while it has
one running. Both are left out when no tab has one, and Home's own background
conversations are never listed. A tab's last 40 messages are searched.

Every tab except Home's also carries `backgroundTaskIDs`: the `subagents[].id`
of each background agent still running there (`[]` when none). Clients keep
older replies they paged in without fetching them again, so a watcher that
finished after its reply left the recent window would otherwise stay "running"
on that device. Clients show any background agent missing from this list as
finished, without Stop.

## Background runs

Each due run and local ingestion incident runs in its own hidden, single-use
session with a fresh model context, so unrelated jobs run in parallel (3 at
once by default; change it under **Mac Settings > Remote control**) and never
add turns to Home chat or wait for it. Jobs that write the same task workspace
or concern the same failing job run one after another, and a repeated trigger
folds into the run already queued or running.

An incident in a repository that an open tab clearly owns (by title, folder or
the repositories it works in) is handed to that tab's queue instead, using
Home's handoff cards and a notification; an incident whose file is already
resolved is skipped. Hidden runs follow the same handoff rules for change work
they discover. Concurrent jobs refresh Apple Mail through
`Scripts/mail-refresh`, which shares one refresh between them. If Mail doesn't
answer it and hasn't written its index for 45 minutes, Mail is frozen: the script
force-quits it, opens it again and finishes the refresh, at most once an hour. It
logs each relaunch in `~/.cache/Cantrip/mail-refresh/relaunch.log` and fails with
an error if Mail still doesn't answer.

Results appear in the Background list (with per-run Stop; the browser Remote's Background panel lists runs and opens the background log; both also list the Mac's long jobs, builds taking turns and other long work, each with the step of its pipeline it's on, see [Heavy builds take turns](updating-and-troubleshooting.md#heavy-builds-take-turns), and each tab's running background tasks, see [Tabs' background tasks](#tabs-background-tasks)), task run summaries,
workspaces and completion notifications (which open the run's report in Home's
background log); finished sessions are removed and their transcripts kept in
that log.

A run can end its reply with up to four card blocks — `weather`, `places` or a
`card` that cites a tool it called (see [Cards](cards.md)). Cantrip strips them,
resolves them on the Mac as the run finishes (no extra model tokens) and keeps
the cards with the run's result, so they show in the Background list, the
task's runs, its workspace and the run's report on every client, and survive a
relaunch. A `card` block's numbers, times and links must be in the cited
tool's output, or it stays plain text. Resolving has a 12-second deadline and
never fails or holds up a run: a card that can't resolve in time is left out.
Runs get no link previews or automatic tool cards. A forecast on a recent
result (the last day) stays live: when a client reads one older than 15
minutes, the Mac rebuilds it in the background (at most every 10 minutes per
place) and the card's Updated time moves. Clients read live cards apart from
the tasks list, so a rebuilt forecast doesn't resend the list, and a forecast
past 15 minutes says "Updating…" until the new one arrives
([Remote Control](remote-control.md)). Notifications and older clients keep
the plain-text summary. A run whose reply ends with a section that begins on its own line
with `Summary:` uses that section (from the last such label, up to 1,200
characters, line breaks kept) as its summary, and its first two lines as the
notification; other runs keep the start of the reply.

After a quit, interrupted tasks run once more and an interrupted incident is
retried once. Home can still discuss or rerun any of them on request.

### What a scheduled-task run receives

A scheduled-task run's message is built for prompt caching:

1. A static protocol that is the same for every task and run. It covers the
   rules, the `cantrip-task-records` and `cantrip-artifact` formats, a short
   handoff route and a read command for records.
2. Persistent memory: core files, the notes list and the maintenance rule.
3. The task's saved instructions.
4. What changes per run: its own workspace schema and records, plus those of
   tasks it lists in `runsAfter` or names by UUID, each with its last run;
   then run notes, time and location, and retrieved memory snippets.

Long record lists show the first records in full (about 12,000 characters
per run), then an index of IDs and titles. The run can print every record
with a standalone `python3 -c` command that reads `tasks.json`.

Scheduled-task runs don't get the open-tab list, other tasks' records or the
task-creation schema. They read the open tabs and active handoffs from
`~/.cache/Cantrip/home/tabs.txt` only when they hand off a fix, and can read a
tab's conversation with `tab read` (never `tab ask`).

Their Copilot sessions start only the MCP servers scheduled tasks use: `homelab`
and GitHub's built-in server, or the list in the `cantripHomeTaskMCPServers`
default. They also leave out built-in tools scheduled tasks don't call
(subagents, `sql`, skills, code search and workflows). MCP tools load on demand
through tool search.

Incident runs keep the full protocol and every tool. In October 2026 this cut
the bills monitor's first message from about 119,500 to about 34,000
characters, and its first call from about 77,600 to under 33,000 input tokens.
Tool definitions fell from 9,357 tokens to about 3,600.

### What a Home chat message carries

On Copilot, Home's static protocol (rules, block formats, handoff and background
guidance) lives in the session's system instructions. It's sent once per
session and survives compaction. Home's session compacts (summarizes older turns)
once its context passes 40% of the window, about 380,000 tokens of a 952,000-token
long context, instead of the CLI's 80%: every model call in a Home turn sends the
whole context, and Home's runtime memory grows with it. Each message carries only
that turn's data:

- the time zone and model IDs
- a one-line index of every task
- the schema and records of the workspaces the message mentions (by title,
  record title or UUID)
- every open tab (with its child tabs), recent handoffs and recent background
  results; the static protocol says how to read a tab's conversation on demand.
  Tabs that are working, waiting for you or most recently active (15 in all) are
  listed with their first and latest requests; the rest get one short line (title,
  state, folder, projects and first request), so Home can hand work to any open tab.
  `tabs.txt` for scheduled-task runs uses the same list.

Home can print any task's records with the same `python3 -c` read command.
Other backends, and council mode, still get the full protocol with every
message. In October 2026 a Home message dropped from about 117,000 to about
21,000 characters, memory included.

On Copilot, data the conversation already holds isn't sent again: when the task
index, the open tabs and handoffs, the background results or memory's core files
and notes list are identical to the copy in an earlier message of the same
Copilot session, the message carries a one-line note instead (with where to read
it fresh). Memory snippets matched to the message always go. Everything goes
whole again on a new session, after the history is compacted (a sharp drop in
context size) and every 20 messages. Replayed on two days of real Home logs in
November 2026, this cuts a Home model call's input by a median of about 38,000
tokens (12.2%): about 15,000 from memory, 14,000 from tabs and handoffs, 7,600
from the task index and 4,600 from background results. Other backends get every
section each time.

## Rules, safety and approvals

Home's rules and safety checks are enforced by Cantrip, not by the model's CLI,
so they hold whichever backend runs Home. Cantrip validates every task, record,
handoff and artifact block (tolerating common JSON slips). When a block is
invalid, or a task or handoff prompt leans on the conversation instead of
standing alone, it asks the same model once, inside the same reply, for a
corrected block. What still isn't saved after that is named, with the reason, in
front of a background run's saved result. Handoffs are briefs (goal, context, constraints, done-when)
that Cantrip turns into a standalone tab prompt with the user's own message.

Before each tool runs in Home (Copilot, Claude Code or a local
OpenAI-compatible model), Cantrip blocks catastrophic commands: administrator
commands, erasing disks or the home folder, piping downloads into a shell,
stopping Cantrip, and writing Home's own state files, under every approval
mode.

Otherwise Home follows the approval mode chosen for its backend. With **Act on
my behalf** on (or Claude's **Allow everything**), Copilot and Claude Code runs,
including scheduled tasks and incident investigations, approve tools and
commands automatically. With a stricter mode, tools ask as usual, and in
unattended background runs sending messages or email, pushing, deploying,
deleting files outside temporary folders and Artifacts, and system changes wait
for approval through a push-notified input request; unanswered after 10
minutes, the step is skipped.

Those requests are answered in place: in Cantrip Agent's Home Background list
(the push opens it on that run; Tasks shows **Respond**) and in a header panel
in browser and Mac Remote, never by opening the hidden run as a tab. See
[background run input requests](remote-control.md#cantrip-agent-completion-notifications).
Local models keep these pauses whatever the setting. Questions the agent asks
you always reach you.

Background runs can't create or change tasks. Copilot Remote (ACP) can run
commands Cantrip never sees, so on it background runs fail closed with an
explanation and the Home chat follows the rules on its own. Codex asks Cantrip
before each command, edit and MCP tool, so Home runs on it with the same checks;
a command other than a plain read that Codex runs without asking stops the run.

## Artifacts

Deliverable files the agent saves in Home's guarded artifact folder appear
automatically in Artifacts and can be permanently deleted from the mobile app.
Images and videos show thumbnails (a video's poster frame about one second in,
with its duration), built on the Mac by the paired
`GET /api/v1/home/artifacts/{id}/thumbnail` route (JPEG of at most 600 pixels;
404 for documents, audio or unreadable media).

Sources get the remote-preview guards: regular single-link files below the
artifact folder, every folder opened without following symlinks, 20 MB and
64-megapixel limits, and videos decoded from a private copy with a 15-second
limit. Thumbnails are cached in `~/.cache/Cantrip/home/thumbnails/` until the
file changes or is deleted.

### Artifacts in the ⌥Space panel

On the Mac itself, the panel's toolbar has an **Artifacts** button (four squares)
while Cantrip Home is on. It lists every artifact newest first, with the same
thumbnails, and a search field that matches title, file name, folder and kind.
Click a row to open the file, the magnifying glass to show it in Finder, or **…**
(or right-click) for **Save As…** (a Save dialog opened in Downloads) and **Copy
Path**. **Open Folder** shows the whole artifacts folder. Opening the list also
picks up files saved straight into the top of the artifacts folder. A row whose
file was deleted outside Cantrip is dimmed and marked **File missing**. Only
regular files inside the artifacts folder open, never a link pointing out of it.

### Saving artifacts on a client

Every client can save the original file, not just preview it: **Save to Files…**
and **Share…** on iPhone (and the Duo, folded or open), **Save As…** on Cantrip
Gateway for Mac and Windows (a Save dialog opened in Downloads), and **Download**
in the browser and Mac Remote. An artifact in a folder (for example
`ddia-knowledge-graph/` with its graph, data and playbook) also offers the whole
folder as one zip.

Files travel only over the paired connection (Tailscale HTTPS or the TLS-PSK
local network) with the pairing token; there are no public or shareable links.
The Mac serves:

- `GET /api/v1/home/artifacts/{id}/file`: the original bytes as an attachment,
  streamed from disk (never read whole into memory), with `Content-Length` and
  the original file name in `Content-Disposition`.
- `GET /api/v1/home/artifacts/{id}/folder`: an uncompressed zip of every
  registered artifact in that artifact's top-level folder (subfolders included),
  named after the folder. Unregistered files in the folder are left out; at most
  1,000 artifacts and 2 GB. 404 for an artifact at the top level.

Only registered artifact IDs are accepted, never paths. Each file is opened
without following a final symlink and checked again by its open descriptor's
real path, so a file swapped for a link after registration can't send anything
from outside `~/.cache/Cantrip/home/artifacts/`. The artifact list reports
`supportsDownloads: true`; clients fall back to the older single-file read on
Macs without it.

## Builds

Cantrip Agent's **Builds** tab lists the over-the-air install page in
`~/Sites/ota` (written by `ota-publish.py`) through the read-only
`GET /api/v1/home/builds` route: entries grouped by `page_key` (else bundle
id), builds newest first, with install links taken from each build's own
`manifest.plist`, plus `GET /api/v1/home/builds/{bundle id}/{folder}/icon`.
Folders without readable metadata, manifest or `app.ipa` are skipped and
counted; symlinks are never followed. Publishing and removal stay on the Mac.

## Goals, Circuit Breakers, and Resource Leases

Multi-stage work can be coordinated as a durable **Goal** (`~/.cache/Cantrip/home/goals.json`)
with a milestone DAG, deterministic exit predicates, stuck-loop circuit breakers, and shared
resource leases (`~/.cache/Cantrip/resource-leases.json`):

- **Home protocol (`cantrip-goal`) & CLI (`cantrip goal`):** Attended Home or Familiar chat can
  emit a fenced `cantrip-goal` JSON object (or run `cantrip goal create|list|show|pause|resume|cancel|evaluate|advance`)
  defining milestones (`dependsOn`, cycle-checked via Kahn's topological sort), `requiredLeases`,
  and exit predicates (`commandExit` with validated non-shell executable + argv, `jsonMetric` dot-path
  threshold checks, `handoffComplete`, and `waiterComplete`). Goals never bypass `AgentPolicyGate` or
  approval prompts; delegated milestones run through normal tab handoffs.
- **Stuck-Loop Detector & budgets:** Every goal and milestone enforces `maxIterations`,
  `maxWallMinutes`, and `maxConsecutiveSameError`. Volatile runtime strings (timestamps, UUIDs,
  PIDs, hex addresses, temp paths, durations) are normalized before SHA-256 error fingerprinting;
  hitting a limit trips the goal to `blocked` or `paused`, releases active leases, and notifies
  Home/Familiar.
- **Resource Leases (`cantrip lease acquire|release|renew|list|status`):** Manages exclusive
  (`capacity: 1`, e.g. `remote-gpu`, `shared-repo`) and counted-slot (`capacity: N`, e.g.
  `build-slot`) resources with TTL and owner PID/tab liveness reclamation. Memory-guarded
  resources (`build-slot`, `--memory-guarded`) evaluate macOS `memory_pressure` and free/compressible
  headroom (`kern.memorystatus_vm_pressure_level` / `kern.memorystatus_level`) before admission.
- **Pre-Merge Gates (`.cantrip/gate.json`, `cantrip goal gate-check`):** Before
  `ChildTabMerge` auto-merges a rebased child worktree into `main`, Cantrip resolves a
  repo-declared gate from `.cantrip/gate.json` (command argv + bounded timeout + opt-in
  bounded `autoFixOnFailure` / `maxAutoFixTurns` + optional `fallbackToMakeCheck`),
  falling back to `.cantrip/pre-merge-check`. Gate scripts must stay inside the worktree
  and pass `AgentPolicyGate`. On failure, the merge is held with exact diagnostics and
  `heldSignature` deduplication so identical failures never loop infinitely.
- **Typed Telemetry & Auto-Regression Guard (`cantrip goal telemetry <id>`):** Goals can
  attach typed KPI collectors (JSON file path, allowlisted command, or read-only MCP tool
  JSON path + `higherIsBetter`/`lowerIsBetter` direction + tolerance threshold + regression
  action `tripMilestone`/`warnOnly`/`triggerDiagnostic`). Snapshots persist per commit and
  milestone in `goals.json` (backwards-compatible with Phase 1 files) and automatically flag
  or trip regressions against the baseline or previous snapshot.
- **Non-Blocking Decision Queue (`cantrip goal decisions`, `cantrip goal decide <id> <option>`):**
  Milestones can emit async 1-tap decision items (choices, recommended option, context summary,
  risk level, and strictly opt-in low-risk timeout auto-default). Pending decisions pause only
  their dependent milestone while unblocked parallel tracks keep running, and never auto-default
  for spending, booking, outbound messaging, deletion, or production actions.
- **Cantrip Hooks (`cantrip hooks list|test|trust|enable|disable|logs`, `GET|POST /api/v1/hooks`):**
  Host-owned, backend-agnostic hooks configured in `~/Library/Application Support/Cantrip/hooks.json`
  and trust-approved per-repo `.cantrip/hooks.json`. Supports `TurnStart` (context injection),
  `PreToolUse` (`allow | block | ask | modifyInput`, running strictly AFTER `AgentPolicyGate`'s hard
  rules with rewritten commands re-validated by `AgentPolicyGate`), `PostToolUse` (sync feedback or
  async notify), `Stop` (deterministic `DONE WHEN` gate), `PreMerge` (composes with `.cantrip/gate.json`),
  and fire-and-forget async `OnApproval`, `OnDone`, and `OnFailure` webhooks/commands. Repo hooks fail
  closed until explicitly approved by composite SHA-256 (covering `.cantrip/hooks.json` and all
  repo-relative scripts); every hook enforces a scrubbed environment, bounded timeout (`1-60s`), and
  explicit `onError` policy (`failClosed` vs `failOpen`).
- **Host API:** `GET|POST /api/v1/home/goals`, `GET|DELETE /api/v1/home/goals/<id>`,
  `POST /api/v1/home/goals/<id>/(pause|resume|cancel|evaluate|advance|telemetry)`,
  `GET /api/v1/home/decisions`, `POST /api/v1/home/decisions/<id>/resolve`,
  Watch P-256 signed `GET /api/v1/watch/decisions` & `POST /api/v1/watch/decisions/<id>/resolve`,
  `GET /api/v1/home/leases`, `POST /api/v1/home/leases/acquire`, and
  `POST /api/v1/home/leases/<id>/(release|renew)`.

