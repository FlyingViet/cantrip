[User Guide](README.md) / Sessions and council

# Manage conversations and compare models

**Platform: macOS.** Session tabs, durable recovery, and council mode are not
yet available in the Windows app.

## Start a separate task

1. Press **Command+T** to create a local session.
2. Use the **folder** button to choose its working directory.
3. Enter the task.
4. Open another tab to work on something else while the first task runs.

Each tab has its own conversation and terminal. Tabs use the Mac's backend and
models unless you give one its own in the tab's **Model Settings** (Backend,
Model, Effort); other tabs keep theirs.

**Command+1** selects the pinned **Remote** tab. **Command+2** selects the
first local session, followed by **Command+3** through **Command+9** for later
local sessions. Click tabs when more are open.

Drag a session tab onto another to move it, or use **Move Tab Left/Right** in
its right-click menu. The Remote tab stays pinned first. The order survives
restarts without switching conversations or interrupting work, and syncs to
Cantrip Remote and Cantrip Agent. Dragging a tab label does not move the
launcher window; dragging the window background still does.

With sections (see [Group tabs into sections](remote-control.md#group-tabs-into-sections)),
the strip shows each section as a pill before its tabs; ⌘2-⌘9 follow that
order. Click a pill to collapse it (busy tabs stay), drag it onto another to
reorder, or drop a tab on it to file the tab. Right-click a pill for Rename,
New Tab Here, Move Section Left/Right, Delete (asks first if it has tabs; its
tabs move back to Tabs and stay open), New Section and Edit Sections. The
folder button after **+** makes an empty section. **Move to Section** in a
tab's right-click menu files it under one.

## Start over or return to an older session

Right-click a local session tab for **Rename Tab** or **Lock Tab**. Names can
contain up to 80 characters; leaving the name blank restores the automatic
label. Names and locks survive restarts, including for empty tabs, and custom
names appear in History.

A locked tab shows a lock instead of its close button. **Command+W**,
**Command+N**, and remote close/reset requests cannot close it or clear its
conversation. Choose **Unlock Tab** first. Locking does not stop work, prevent
new messages, or disable Stop, Resume, or queue removal. It is protection
against accidental deletion, not an access-control password.

Private tabs retain their name and lock only in memory; enabling private mode
still scrubs saved data, and private tabs are never exposed remotely.

| Goal | Action |
|---|---|
| Start a new task while keeping the current conversation | **Command+T** |
| Reset the conversation in the current local tab | **Command+N** |
| Close a local tab | Its **x** or **Command+W**; a normal session is archived |
| Reopen an archived session | Click **History**, then **Open** beside the session |
| Find recent archived sessions | Open the **Sessions** button's menu |

Use a new tab, rather than resetting, if you want to preserve an ongoing
conversation. Closing a tab cancels its active run and archives its transcript;
it is not a way to keep a job running in the background. Switch tabs or hide
the panel instead. Closing is not the same as deleting a session permanently.
The History view's delete control is permanent; private sessions are not
archived for later recovery.

### Start fresh but keep the history

When a tab keeps failing because of something earlier in its conversation,
right-click it and choose **Start Fresh** (also next to **Model Settings** in
Mac/browser Remote and Cantrip Agent). The tab keeps its name, folder, model
settings, lock and every visible message. A divider, *Started fresh — earlier
messages aren't sent to the model*, marks the point: the next prompt starts a
new model session with none of the earlier turns, and later context recaps
only include turns below the divider. Earlier messages stay readable. It works
on locked tabs, but not while the tab is running, has queued messages or a
running shell command. Cantrip Home's chat can start fresh too, from its menu
(on the web page, **Start Fresh** beside Tasks while Home is open): the next
message starts a new conversation, and Home still has its memory, tasks and
instructions. Home's background runs and the Muse tab don't start fresh.

If the same model error ends two attempts in a row (for example a model
declining, then `400 The requested model is not supported`), the error row
offers **Start Fresh** and **Change Model**.

### Delete a message

To remove a prompt and its reply, for example one that shows a password, choose
**Delete Message…** and confirm. On the Mac, hover over the message and click
the trash button, or right-click it. In Mac/browser Remote, hover and click
**Delete…**. In Cantrip Agent and Gateway, open the message's menu. It works in
every tab, including Cantrip Home's chat, but not while the tab is running.

Deleting either the prompt or its reply removes both, with any errors and late
background results in the same thread. The Mac removes them from:

- the tab's saved conversation and its run journal (with the tool output);
- the day's memory session log in the vault;
- the prompt as quoted in `Cantrip.log`;
- the model's context: each backend starts a new session for the next prompt
  with the history that's left;
- the backend's own transcripts of this tab: Copilot's session folders and its
  `session-store.db` index, Claude Code's session file and Codex's rollout file.
  Copies quoted elsewhere, such as recapped history, are replaced by
  `[deleted message]`.

Paired devices drop the messages too. Deleting can't be undone. Notes that the
agent or memory upkeep already wrote, files and screenshots it saved, and
Antigravity's own transcripts aren't changed; edit those yourself.

## Send instructions while the agent is busy

| Goal | Mac shortcut | What happens |
|---|---|---|
| Send naturally | Type a message, then **Return** | Auto decides from the message and current task |
| Always do this next | Choose **Queue**, then **Return** | Adds it to the queue without classification |
| Stop this approach and do something else | Type new instructions, then **Command+Return** | Interrupts and redirects the active run |
| Add information without interrupting | **Option+Return** with local Copilot or Claude Code | Sends context without stopping the current task |
| Cancel without sending a new prompt | Click **Stop** | Cancels the active run |

Check the visible queue before walking away. Remove unwanted queued items
with their remove control. Hiding the panel does not cancel the task.
Manual delivery choices apply to one message, then return to **Auto**.
Inject uses local Copilot's native `session.send` immediate mode or Claude's
streaming input. Other backends (including Copilot Remote/ACP), council runs,
and sessions still preparing their context queue the message instead.

Copilot applies steering before its next model request, after any already
committed tool calls. If that opportunity has passed, Copilot processes the
context immediately after the current turn. **Accepted** means Copilot received
the message, not that the model has already consumed it. Queue still means
"do this next"; Redirect and Stop remain explicit interruptions.

Each local Copilot tab keeps its own native SDK session across successful
turns, and saves it, so after Cantrip restarts the tab resumes the same session
instead of starting over (private tabs save nothing). Turns another backend
answered meanwhile go in front of the next message. Node.js and a recent Copilot CLI with a matching bundled SDK/runtime
are required (exercised with CLI 1.0.83). A missing/incompatible runtime is
reported rather than silently replaying the task with another transport.
Changing model, effort, context tier, action policy, subagent setting, or working directory takes
effect on the next request by starting a fresh runtime with recent conversation
context: a short summary of earlier topics, up to two related older turns, and the
three most recent turns in full (one over 16,000 characters keeps its start and
end). Stop/reset closes the runtime; checkpoint recovery remains Cantrip's
safety net after an interruption.

Non-private injections are journaled before submission and sent in order.
Acknowledgements and native message IDs are saved. An uncertain delivery stays
visible in the transcript and is not automatically resent. Recovery retains
the added instructions and steps from before the injection; it must still
verify which external actions completed.

### How Auto decides

Idle sessions send immediately, with no router call. During a single-agent
run, a small independent inference reads the new message, current task,
bounded recent conversation, current activity, and pending prompts. It has
no tools, repository exploration, or task-execution permissions.

- Useful context is injected where supported (confidence at least 0.80).
- Clear corrections or replacement tasks redirect (confidence at least 0.95).
- Clear cancellation stops the current task but keeps pending messages on hold.
- Follow-up tasks, questions, ambiguity, and router errors stay queued.

Decisions must cite text from the new message. This is semantic classification,
not keyword matching: "stop the server" while editing documentation is not a
request to cancel the agent. The status line explains the decision or fallback.
Model confidence is not a guarantee; explicit Stop and manual overrides remain
available.

Copilot uses `claude-haiku-4.5` through the authenticated CLI (0.33 premium
requests a call); Claude uses `haiku`. Both run with tools and customizations
disabled, outside the repository. A JSON answer wrapped in a code fence or
followed by an explanation still counts. The Local Model lane uses only its
configured OpenAI-compatible endpoint and model, never a cloud fallback.
Routing can consume provider usage. The inference deadline is 12 seconds (45
for child-tab plans, which are made while the tab works). Codex and Copilot Remote (ACP) currently queue with an
explanation because they do not expose an isolated tool-free router here.
Councils, shell/slash commands, and messages over 6,000 characters also queue
without classification.

Messages enter the durable queue before routing (except in private sessions).
Late results cannot interrupt a newer or completed run. A newer submission
supersedes an unfinished routing decision; the earlier message remains queued.
Cancel/reset/removal invalidates pending decisions. Staged files and selected
text are bound to their submitted message rather than a later draft.

### Parallel requests

When a local Copilot tab is busy and you send something independent of its
current task (a side question, a status check, work in another project), Auto
hands it to the running agent, which starts a background `side-*` subagent and
keeps working. The subagent appears in the monitor like any other, and its
answer is posted in the same chat. If the main task finishes first, the run
stays open and Cantrip wakes the agent to report. Requests that depend on or
touch the same files or state as the current task still queue. This needs
subagents and tools enabled; other backends queue as before.

### Combined queued messages

Before the next queued message runs, the same tool-free router checks which
later queued messages belong with it (refinements, corrections or next steps
for the same task) and runs them together in one turn; unrelated messages keep
their order and run after. The decision is made while the current task is still
working, so the next turn starts without waiting. Each message still appears as
you wrote it, and the run journal claims all of them at once so recovery never
repeats one. Commands (`!`, `/`), councils, Private Local and automated Home
runs stay one at a time.

### Send now

A queued message has a **Send now** action on the Mac (the arrow button on its
row), in Cantrip Agent and in the Mac's Home window. It delivers the message
without waiting for the current work. A busy Copilot task moves whatever step
it was blocked on (a long command or a synchronous agent) to the background and
keeps background agents running. Commands, councils and backends without live
input redirect instead. See [Send now details](remote-control.md#see-queued-prompts-in-cantrip-agent).

### Handoffs at a pause

A tab can stay in one turn for hours when it keeps starting background watchers
(`watch-*`) and is woken by them. A Cantrip Home handoff queued to such a tab
doesn't wait for the turn to end: when the turn's own work stops and only
background tasks remain (the status reads *Background watcher running* or
similar), the first queued handoff joins the turn, the way Send now does, but
without moving any step to the background. The turn reads it after a short
note from Cantrip saying it's a new request delivered at a pause, so the agent
finishes or schedules its current step first; the transcript and Home show the
handoff as written, and Home's card follows it as running. Background tasks
keep running.

- One handoff per pause, in queue order: the next one waits until the turn has
  resumed and paused again.
- It's claimed from the queue before it's sent, so it's never delivered twice.
  If the turn can't take it, it goes back to its place (and out of the
  transcript) and is tried at the next pause, or runs when the turn ends.
- What still waits for the turn to end: a handoff with `dependsOn` or one the
  queue planner says needs an earlier queued message or a running child tab,
  your own queued messages, a paused queue, and Private Local tabs. A handoff a
  child tab is being set up for (Run in Child Tab, `childTab`) or that auto-fork
  will start in a child tab goes there instead, as before.
- Copilot and Claude Code report these pauses; Codex and backends without live
  input keep the old behavior.
- The end of a `cantrip schedule wait` waiter joins a running turn the same
  way, and needn't wait for a pause: see [Cantrip Home](cantrip-home.md) for
  the rules that keep these notices from piling up in a busy tab's queue.

### Child tabs

A queued message that doesn't depend on the current task can run in parallel
in a **child tab**: its own tab, nested under the parent, with its own git
worktree and branch, merged back when it's done. The worktree starts with
copy-on-write clones of the parent's installed packages where the lockfiles
match ([details](updating-and-troubleshooting.md#new-worktrees-reuse-installed-packages)).

- **Plans:** while a tab works, the same tool-free router suggests a plan for
  each queued message, shown as a chip on its row: *Independent: can run in a
  child tab*, *Batched: same tab-list code* (it overlaps the current task or
  another queued message, so it runs with it), *Waits: releases run one at a
  time*, or *Runs after the current task*.
- **Auto-fork:** a queued message the plan rates independent starts in a
  child tab on its own when it was sent with **Auto** delivery (once routing
  has left it in the queue), queued from a paired device (Cantrip Agent, the
  Gateways, the browser), or is a Cantrip Home handoff that doesn't say it
  depends on other work. An explicit **Queue** on the Mac still means "after
  this"; its chip says *Independent: queued with Queue, so it waits for Run in
  Child Tab*. Cantrip first checks what it knows for sure: the message's likely
  files (from the plan, plus paths the message names) must not be ones the
  parent has uncommitted or edited in its recent replies, and the parent must
  work in a git repository. Work that only reads, reviews, audits or plans
  (including a plan that ends with a question) needs neither. Otherwise it
  stays queued and its chip says why (*Runs after the current task: it also
  changes CantripHome.swift*). Each pass starts every eligible message the caps
  allow, not one at a time. A request the router sends to a background agent
  (*parallel*) still goes there. Its card says *Started automatically*. Turn it
  off in Settings (**Start independent queued messages in child tabs
  automatically**).
- **Dependencies:** the plan names the queued message (or running child tab) a
  message must run after, because it needs that work's result or changes the
  same code. When the first of such a group starts in a child tab, the
  messages that depend on it go with it, into that child's queue, and run there
  in order on the same branch (at most 3 per child). A message that depends on
  a running child, or would change files that child expects to change, joins
  that child's queue the same way. Either way it leaves the parent's queue, and
  a Home handoff follows it into the child.
  A handoff that names another one (`dependsOn`) also waits until that one is met, not
  just finished; the rest of the queue goes round it
  ([Handoffs](cantrip-home.md#answer-in-home-or-hand-off-to-a-project-tab)).
- **Caps and waiting:** at most 3 child tabs per tab and 4 overall by default
  (Settings: **Child tabs per tab** and **In all**). Auto-fork also checks the
  Mac first: it waits while the load is above one per core or less than 15 GB
  is free where worktrees live, runs one fewer child overall while the load is
  above 0.7 per core or less than 30 GB is free, and work that needs a
  Simulator waits while as many are leased as the pool lets run at once
  (`simulatorPoolMaxBooted`, default 2). A waiting message keeps its place and
  its chip says what it waits for (*Auto-forks when a child tab finishes (3 of
  3 running for this tab)*, *Auto-forks when the Mac is less busy (load 12.5
  on 10 cores)*); Cantrip checks again when a child stops and every minute
  while something waits. **Run in Child Tab** starts one now regardless of the
  Mac's load, up to the caps.
- **Run in this tab instead:** while a child works, its card can send the
  request back: the child stops, its branch and worktree are deleted, and the
  request goes to the front of the parent's queue (it won't be auto-forked
  again). The card then reads *Moved back to … 's queue*.
- **Start one:** **Run in Child Tab** on a queued row (the branch button on the
  Mac, in Cantrip Agent's and the Gateways' queue sheets, the button in the
  browser). The message leaves the queue and starts at
  once in a new tab after its parent, in the parent's section and with its
  model settings. The parent stays selected. The child gets the request as
  written plus a short brief (its worktree and branch, the parent's latest
  progress, the shared-resource rules and the parent's ID, so it can read the
  parent's conversation when it needs context), not the parent's history.
- **Home handoffs:** when the queued message is a Cantrip Home handoff, Home
  follows it into the child tab, whether it started there with Run in Child
  Tab, by auto-fork, or because Home asked (`"childTab": true` in its handoff,
  or `cantrip handoffs fork HANDOFF_ID`; same checks as the button, and a
  handoff with `dependsOn` stays queued). Home's card shows it working in the child, reports the
  child's reply when it finishes, then adds the merge outcome. If you discard
  the child or close it before it finishes, the card says so, and Run in this
  tab instead puts the handoff back in the parent's queue. See
  [Cantrip Home](cantrip-home.md).
- **Worktree:** when the parent works in a git repository (its folder, the
  repository the plan names, or the one its recent commands used), the child
  gets `~/.cache/Cantrip/worktrees/<id>` on `cantrip/child/<title>-<id>`,
  branched from the parent's HEAD and locked so storage cleanup skips it.
  Without a repository the child shares the folder and has nothing to merge.
- **Checkout behind its upstream:** when the parent's checkout is behind the
  branch it tracks (Cantrip fetches it when the child starts), the child
  starts from that remote branch instead, for example `origin/master`, because
  the checkout isn't a current copy of it. A checkout that stays put on purpose,
  such as a project's live runtime folder, can be pinned with
  `git config cantrip.childTabs remote` (`local` pins the usual merge). When
  such a child finishes, Cantrip fetches again, rebases its commits onto the
  remote branch in the child's own worktree and pushes them there, fast-forward
  only and never forced. If the branch moved before the push landed, it
  fetches, rebases and pushes again, up to 3 times, then the card says so.
  It doesn't wait for the parent to be idle, and never changes the parent's
  checkout, index or branches. The card reads *Pushed to origin/master · 3
  files +40 −2*, and the parent's model is told the work is on the remote,
  not in its checkout. A rebase conflict asks like a merge conflict; **Keep
  both** asks the parent to finish the rebase in the child's worktree, and
  Cantrip pushes it when the parent's turn ends. A checkout that is current
  but has uncommitted edits keeps the usual merge.
- **Watch and steer:** open the child from its card or the tab list to watch
  it, send messages or answer its questions. The parent's model can steer it
  too, with `tab ask --steer` (see [Look into other tabs](#look-into-other-tabs)).
  It can't start children of its own and can't be moved away from its parent.
- **Stays open for its waits:** a child whose turn ends while a
  `cantrip schedule wait` it started is still open isn't finished. Nothing is
  merged and the tab stays, also when its own checkout has no changes because
  the work is in another repository. The card names the wait (*Waiting on “…”
  · until 5:14 PM*) and the wait's end starts the child's next turn. If the
  wait is cancelled, the child finishes at Cantrip's next check, within 15
  seconds. So a child must never wait for its own commits to land.
- **Stays open for its handoff:** a child with nothing to merge also stays
  while a Cantrip Home handoff in it still runs or is being checked, and while
  its Done when isn't confirmed (*Nothing to merge; open because its handoff's
  Done when isn't confirmed*), for up to 72 hours. You or Home can continue it
  there with its context. It closes by itself once the handoff is met, or when
  you close the tab. A child with commits merges as below whatever the check
  says, because a Done when often asks for the merge itself.
- **Merge back:** when the child finishes, Cantrip commits anything it left
  uncommitted and merges it right away, even while the parent is mid-turn, so
  branches land while they're fresh. A merge into a busy parent's checkout runs
  only when all of these hold, checked just before it:
  - nothing is staged in the parent's checkout, no git command holds its index
    (`index.lock`), and no merge, rebase, cherry-pick or revert is unfinished;
  - `git merge-tree`, which touches nothing, finds no conflict;
  - none of the files the merge changes has uncommitted or untracked changes
    of the parent's.

  Then it runs `git merge --no-ff` into the parent's branch (git itself refuses,
  changing nothing, if a file changed in between) and removes the worktree and
  branch. The parent's uncommitted and untracked files are never touched,
  stashed or committed. Otherwise the child stays **Done** and the card says why
  (*Waiting: the parent tab has uncommitted changes to README.md, which this
  merge changes*); Cantrip checks the checkout every 30 seconds and tries
  again once it changed (a commit, a file edited, added or unstaged), and again
  when the parent's turn ends, as before. A merge that would conflict changes
  nothing while the parent works; at the parent's idle point the card asks how
  to merge it (below). A build the parent is running in its checkout may see
  the new files; the parent is told (below).
- **Checks before the merge:** a project with `.cantrip/gates.json` has its
  ship gates run first, on a frozen checkout of the exact commit that will
  merge (`~/.cache/Cantrip/gate-snapshots`), never in the child's worktree.
  Package files missing there are restored from another checkout before anything
  builds; when none has them and SwiftPM can't download them, the gate is put off
  as a problem with this Mac, not failed.
  Edits made in the worktree meanwhile change neither what is checked nor
  whether a pass counts, and only the checked commit merges. Each pass is kept
  for that gate's inputs: when one gate fails or has to wait, the next try
  runs only the gates that haven't passed.
  `.cantrip/gate-scheduling.json` says how gates may be scheduled (it never
  changes what they run, and a merge reads it from the base commit): `light`
  gates overlap, `build` gates take a build slot (Settings › Home & tabs:
  two at once, one while the Mac is busy) before their timeout starts,
  `timing` gates (frame pacing, stalls) run alone and only once the CPU has
  been 60% busy or less for two samples in a row, and a `simulator` gate
  leases its own Simulator, released when it ends (it waits for the Simulator
  first and takes its build slot after, so a gate in the Simulator line never
  holds up builds). A gate that runs `swift test` compiles first, under a limit
  of its own (four times the gate's, 600 s at most), so its timeout judges its
  tests and not how busy the Mac was while it compiled; the log line gives both
  times. One stopped at its timeout holds the merge as *timed out*, not
  *failed*, until you choose Try Again or the child commits. A gate that can't get the
  Mac (no headroom, slot or Simulator in time), or that something outside
  killed, is not a failure: the card reads *Waiting: pre-merge check (…)
  hasn't finished: …*, and Cantrip tries again within two minutes. A gate
  with a `fleet` entry may run on another fleet Mac instead
  ([gates on other machines](headless.md#gates-on-other-fleet-machines)).
  `cantrip gates schedule` shows where each gate would run right now and why.
  You approve what `.cantrip/gates.json` may run, version by version, for the
  repository and all its worktrees. Approving a new version keeps the older ones
  approved, so a child tab that started before the change still passes. When
  the branch a merge lands on has a version you haven't approved, the child
  reads *Waiting for your approval* and Cantrip Home shows one card with what
  changed since the version you approved last; approve it there or run
  `cantrip gates trust --ref origin/main` in a terminal (it touches no
  checkout), and the waiting merges go on by themselves. Cancel means no: that
  version isn't asked about again, and the command still works.
  `cantrip gates trust` refuses to run from a tab, an agent or a hook.
  `--revoke` takes every approval of the repository back.
- **When a child changes what the check runs:** nothing of the child's runs and
  nothing lands. The child reads *Waiting for your approval* and Cantrip Home
  shows one card per file with its diff against the branch it lands on. It
  covers the Makefile (also added or removed), `.cantrip/gate.json` and the
  scripts it names, `.cantrip/pre-merge-check`, and the child's own
  `.cantrip/gates.json` and its scripts. Your yes covers that file from exactly
  that base to exactly that content, so any later edit asks again; the merge
  then goes on by itself. Cancel means no: the merge stays refused until the
  file changes or you choose Try Again. Only the card approves, never a command
  or an agent. Still refused without a card: `.cantrip/hooks.json` and the
  scripts it names, a deleted `.cantrip/gates.json`, a link in place of a file,
  a changed executable bit, and a copy on disk that isn't the committed one. A
  card doesn't cover files the Makefile or a script calls or includes. The
  Watch approves only a diff short enough to show whole. Choosing a side of a
  conflict asks too.
- **Checks running:** while a child's merge or its pre-merge gates run, the
  child and the parent whose queue it holds list under **Active** with a
  checklist mark and **Checks running** (the row reads, for example,
  *Merging · running checks (make check)*; the parent's names the child), on
  iPhone, iPhone Duo, iPad, the Mac's Home window, the browser Remote and
  Windows. A tab running its post-turn gate shows the same. A **Try Again**
  replaces the card's last failure with that line as soon as it starts, and
  the new result shows when it ends. It is not the hourglass *Waiting* of a
  tab parked on a `cantrip schedule wait`; Working and Needs input come
  first, and a tab with both checks and a wait shows Checks running.
  Clients get it from the session list's additive `checksRunning` and
  `checksDetail` fields (older Macs don't send them; nothing changes there).
- **Merge only when idle:** a tab whose project needs merges at a safe point
  can keep the old behavior: **Merge Child Tabs Only When Idle** in the tab's
  menu on the Mac, the same checkbox in the browser Remote's tab settings, or
  `mergeChildTabsWhenIdle` in `POST /api/v1/sessions/{id}/metadata`. Its
  finished children wait until its turn ends (and before its next queued
  message), and their cards read *Done; merges into main when the parent tab
  is idle*. Children that push to a remote branch (above) never wait. A merged
  child closes; its card still opens the conversation. The card moves to the
  end of the parent when the child reaches an outcome, and stays in place after
  that, also when Cantrip restarts.
- **Conflicts:** nothing is written. The card asks: **Keep both, then run the
  tests (Recommended)** queues a merge request in the parent tab, which resolves
  it and commits; **Keep main's version** or **Keep the child's version** merge
  with that side winning the conflicting lines; **Leave it unmerged** keeps the
  branch for later (**Try Again** or **Discard**). If uncommitted edits in the
  parent's checkout touch the same files, or a merge, rebase, cherry-pick or
  revert is unfinished there, the merge waits; the card names the files in
  the way (*Waiting: uncommitted changes in Cantrip (README.md) block the
  merge*). It tries again every 2 minutes and when the parent finishes a turn
  (**Discard** drops a waiting child whose work is already in elsewhere);
  Cantrip never aborts work it didn't start. While a merge
  runs (seconds), new messages to the parent wait in its queue.
- **Your work is kept:** a child's worktree is deleted only once everything in
  it is committed and merged (or you choose **Discard**). If Cantrip can't
  commit the child's last changes (a signing prompt, say), the card says so and
  keeps them; commit them, then **Try Again**.
- **The card:** one per child in the parent, updated in place: "Child tab ·
  title", a tag with the request that expands inline to replay the full
  conversation (every prompt, full Markdown replies, folded progress notes,
  generated images, cards and changed files with line counts — without
  restoring closed tabs), the summary, and its state (Working, Needs your
  answer, Merged into main · 4 files +169 −9, Merge conflict, …). While the
  child is still open, **Open Tab** switches to it; once merged or closed,
  **Open Conversation** expands or hides the full replay inline.

#### Landing line

When two or more finished, non-held child tabs push to the same remote branch
of a repository (and no trusted `.cantrip/release-train.json` claims them),
Cantrip lands them together through a landing line instead of one at a time:

1. Eligible children are ordered by `dependsOn` first (explicit child/handoff
   dependencies win over finish time), then by `finishedAt`.
2. Per-child holds stay per child: a child waiting for a `.cantrip/gates.json`
   or `Makefile` approval card, with an unfinished git operation, uncommitted
   leftovers that can't be committed, or an unchanged failing commit is skipped
   and keeps its place while the rest land. A child that conflicts while
   stacking goes to the same conflict card (and parent-tab resolution) as today.
3. Survivors are stacked in a detached scratch checkout
   (`~/.cache/Cantrip/landing-line/<repo>/checkout`) on top of the fetched
   `origin/<base>` — never touching the parent checkout or pushing unpushed
   local commits.
4. The repository's ship gate runs once on the top commit, choosing path-scoped
   `.cantrip/gates.json` gates from the union of all stacked children's files.
   Nothing reaches the remote untested: Cantrip verifies the pushed tree equals
   the tested tree and pushes fast-forward only (never force-pushing).
5. On a gate failure, Cantrip finds the first child that breaks the stack in
   prefix order (`A`, then `A + B`, …), returns that child to waiting with its
   failure text and diagnostic, and stacks, tests, and lands the rest.
6. If `origin/<base>` moves from outside during verification, Cantrip fetches
   the new tip, rebuilds the stack on top of it, re-tests, and pushes
   fast-forward.

A single finished child always lands via the existing single-child path
untouched. Detecting whether a child's work already landed uses `git cherry`
patch-ID matching in addition to commit ancestry, so rebases do not confuse
landed checks. To switch the landing line off and return to one-at-a-time
remote merges, run `cantrip config set childTabsLandingLine false` (or uncheck
**Land finished child tabs together** in Settings → Child Tabs).

#### Stacked child tabs

When a handoff depends on unfinished work running in a child tab of the same
parent and repository, Home can pass both `"childTab": true` and `"dependsOn"`
naming that child tab's handoff (or `"$prev"` in a batch) to start immediately
in a child tab **stacked on** that child's branch instead of waiting in the
queue:

1. The upper child's branch starts at the lower child's current tip, so its
   checkout already has the lower child's committed files while its diff, file
   counts, and card show only its own changes (`baseCommit..branch`).
2. Whenever the lower child gets new commits or is rebased, Cantrip
   automatically restacks the upper child onto the lower child's new tip
   (`git rebase --onto`), preserving commits and uncommitted work (including
   untracked files). If restacking hits a conflict, Cantrip aborts the rebase,
   leaves the upper child's branch and uncommitted work unchanged, and reports
   the conflict to the upper child's tab.
3. The upper child never lands ahead of the lower child; when both finish, they
   land in order through the landing line in one ship-gate run and one
   fast-forward push.
4. If the lower child is discarded or fails for good, Cantrip holds the upper
   child and asks whether to **Move onto `<base>`** (`moveToBase`) or
   **Discard** it — never deciding silently.
5. Stack depth is capped at 3 (`A → B → C`; a 4th stays queued with the reason),
   and normal child-tab limits (5 per tab, 6 overall, no private tabs) still
   apply. `dependsOn` targeting work that is not in a child tab stays queued as
   before. Every client (Mac, iPhone/iPad, Web, Windows) displays
   `stacked on <X>` on stacked child tabs.

#### Release train

When a repository commits `.cantrip/release-train.json` and this Mac trusts it
(`cantrip train trust` in the repository; `cantrip train show` prints it
first), finished child tabs that push to the same branch ship together instead
of one at a time:

1. The first finished child waits up to `collectSeconds` (default 120) for
   others still working on the same branch; with none working it leaves at
   once. Children that finish while a train runs leave with the next one.
2. In finish order, each child is applied onto the train's own checkout
   (`~/.cache/Cantrip/release-train/<repo>/checkout`) at the fetched target,
   and its pre-merge gates run as it boards: a gate whose inputs didn't change
   in combination keeps its stamp from the child's own run, so only what the
   combination changed runs again. A child that conflicts with one ahead of it,
   or fails a gate on top of the others, comes off the train.
3. The `verify` commands (for Cantrip, `make check`, `swift test` and
   `Scripts/verify-gate`) run once on the whole train, then the one `build`
   (`make app`). If a check fails, Cantrip finds the child that brought the
   failure in by halving the train, takes it off and checks the rest again.
   If the target fails by itself, no child is blamed and nothing is pushed.
4. The survivors go to the target in one non-forced push. If it moved
   meanwhile, they wait for the next train.
5. The one build is installed (`install.kind` `cantrip-host` stages it beside
   the running app, where the engine installs it once nothing is running) only
   when no [deploy hold](#deploy-holds) is active. A newer train's build
   replaces one still waiting.

Each card shows its own result: *Release train T-1a2b3c to origin/main:
verifying with 2 more*, then *Pushed to origin/main · 3 files +40 −2 ·
install waits for deploy hold “…”* (and what the install did), or *Waiting:
release train T-1a2b3c returned it: gate alpha-tests failed with it on board
(failing: test_name)*. A returned child's tab gets the failing output and the
children that shipped; it boards the next train once a fix is committed on its
branch (a retry of the unchanged branch checks nothing). After three returns
the tab isn't asked again. Nothing is skipped or forced to make a train pass.
Without a trusted config, children land one at a time as above.

On a Mac whose host is built another way (a signed build from a branch with
private changes), `~/Library/Application Support/Cantrip/release-train-local.json`
names this Mac's own `build` and `install` commands per repository path; with
neither, its trains merge and verify but build and install nothing.
`cantrip train status` lists the last trains, builds waiting to install and the
holds they wait for.

#### Deploy holds

A deploy hold keeps Cantrip installs and restarts away while something depends
on the running build or the fleet: a measurement of this build, a benchmark, a
sweep. Active holds are:

- a wait started with `cantrip schedule wait --hold-deploys`, while Cantrip
  lists it (so it holds until its tab has been woken with the result);
- a lease the fleet names exclusive (`gateOffload.exclusiveLeases` in
  `workers.json`), while held;
- a protected process (`gateOffload.protectedProcesses`) running on a fleet
  Mac, checked over SSH at most every 90 seconds;
- a saved hold: `cantrip deploy-hold add --title TEXT [--until TIME]
  [--wait WAIT_ID] [--lease NAME]`, ending at its time, with its wait or lease,
  or after a day; `cantrip deploy-hold release ID` ends it now.

While one is active, a staged update stays staged (also across a launch),
`cantrip restart --now` is refused, `--when-idle` waits, and a release train
keeps its build. `cantrip deploy-hold list` shows what holds now;
`cantrip status` names it beside the update that waits.

### Reply to a specific response

Click or tap **Reply** on any Cantrip response (or on a response inside an
expanded child tab's conversation) to quote it in the composer and ask Cantrip
to clarify or address specific parts. On macOS, Windows and the browser,
selecting a passage inside a response before clicking **Reply** quotes that
exact passage. The user's sent message displays a compact quote banner above
the bubble (tapping it jumps back to the referenced response), and the model
receives the referenced response or quoted passage as structured context even
across long histories, queued messages, Start Fresh dividers, or merged child
tabs. Deleting a referenced message scrubs its quote preview to
`[deleted message]`.
- **Told about every merge:** a merge that lands while the parent works is
  steered into its running turn (Copilot, Claude Code, Codex): the child's
  title and ID, the merge commit, the child's commits and the files that
  changed under it, with a reminder to re-read them before editing. When the
  turn can't take a message (it's waiting on a background task, say), and for
  merges at an idle point, the parent's next message says the same, commits
  included.
- **What the parent's model sees:** with each of its messages, a digest line
  per child that is working, needs an answer, waits to merge or has a conflict:
  its state, the step it's on, its latest line of prose, its changes against
  where it started (committed and uncommitted, with line counts, up to 6 files)
  and its commits (the latest 3), plus any files the parent's checkout also
  changed since then: *"Write the parser" (ID): working · now: Edit
  Parser.swift · latest note: "I'm reading the header list now." · changed vs
  main: 3 files +2 −0: Parser.swift +1 −0, a.txt +1 −0, notes.md (new) · 2
  commits: 1a2b3c4 Add the parser; 5d6e7f8 Handle comments*. Each line is
  capped at 700 characters and all of them at 2,800; the rest are counted. The
  instructions above the lines ask the model to check them (or `tab read` the
  child) before starting work that may overlap a running child. Each outcome
  (merged, no changes, unmerged, failed, stopped, discarded) is told once: its
  title, request, state, summary, files and commits. The model reads a child's
  conversation only when it needs the details (`tab read`) and can ask or steer
  a child (`tab ask`, below). Nothing more of the child is pasted in.
- **Progress while the parent works:** Cantrip reads each running child's
  checkout every 45 seconds, read-only (`git --no-optional-locks`: diff against
  its start, untracked files, commits; nothing in the child's worktree is
  written). When a child makes a new commit, the parent's running turn gets
  that child's digest line, at most once every 3 minutes per child, not on
  every step. When a child changes a file the parent's checkout also changed
  since the child started (uncommitted, or committed by the parent or a merged
  sibling), both tabs are warned once per file, naming the files and how to
  ask the other tab. Both go through the same channel as merge notes; a turn
  that can't take a message hears it with the next one. Private tabs are
  never read or described.
- **Guardrails:** the caps above (3 per tab and 4 overall by default). Children run
  with the attended guardrail. Simulator runs (`xcodebuild test`, `simctl`)
  take turns across children and wait for any other Simulator build or test on
  the Mac. Restarting or deploying Cantrip, TestFlight uploads, releases and
  device installs are refused in a child; it says so in its Summary and the
  parent runs them after the merge. Home, Private Local and Private tabs can't
  start child tabs.

Records live in `~/.cache/Cantrip/child-tabs.json`; after a relaunch, running
children resume like any tab and finished ones merge as above.

### Look into other tabs

A tab's model, Cantrip Home and you can look into other tabs on demand instead
of having conversations pasted into every message. Models get tab IDs (Home's
tab list, the parent's child lines, a child's brief) and these commands; the
command is Cantrip's own binary, since agent shells don't have `cantrip` on
their PATH.

- **`cantrip tab list`:** open tabs with their IDs, state, folder and child
  tabs (archived children too).
- **`cantrip tab read <ID>`:** a tab's recent turns as plain text (default 3;
  `--turns N`, `--all`; long messages keep their start and end unless
  `--full`), plus whose child it is, its children, and what it's doing now.
  The ID may be its first 8 characters. Open tabs are read live; closed tabs
  and archived child tabs from their saved conversation. Read-only: it adds
  nothing to the tab.
- **`cantrip tab model <ID> [MODEL|fast|standard|deep|default] [--effort E] [--backend NAME]`:**
  with only the ID, the tab's backend, model, effort and who chooses the model:
  *Pinned by you*, or *Routed* when Smart tier routing picks it per turn (a
  tier, the Mac's default, or a child tab's inherited copy of its parent's
  pin). With a model name it pins that model; a tier or `default` hands the
  choice back to routing. It saves through the same revision-checked path as
  Tab Settings, so the tab must be idle, and needs no pairing token. Cantrip
  Home, the terminal, the tab itself and its parent may use it; Home can also
  send a `cantrip-tab-control` block with `"action":"model"`.
- **`cantrip tab ask <ID> "question"`:** a temporary, read-only copy of the
  tab answers. It is a fresh session of the tab's backend and model, in its
  project folder, given its conversation (a compact summary of earlier turns
  and the recent ones), the turn it's working on now with its steps and reply
  so far, what waits in its queue, and its memory notes (read-only). It starts
  at once, even while the tab works, and the tab's running turn, queue,
  history and child tabs don't change. It may read files, logs, git state and
  conversations and run read-only commands (`git status|log|diff`, `ls`,
  `grep`, `gh run view`, `defaults read` and the like); edits, other programs,
  commits, pushes, builds, the web, MCP tools, handoffs and messages to other
  tabs are refused, and nothing waits for your approval. When the answer needs
  a change, it says so and suggests a handoff. The command prints the reply
  (it waits up to 15 minutes; `--wait SECONDS`, `0` to return at once) and the
  asker gets a card: *Asked Docs*, then *Answer from Docs* with the reply. If
  the command stopped waiting, the reply comes with the asker's next message
  instead (`cantrip tab reply <askID>` checks it). The copy has a 5-minute
  inactivity watchdog (re-armed on every tool step, thinking delta, text delta,
  status or heartbeat) and a 15-minute total ceiling; once it answers, fails or
  stops, its backend session is deleted
  (Copilot's session folder and index rows, Claude Code's, Codex's and
  Antigravity's session files, and its defaults); if Cantrip quits first, it's
  deleted at the next launch. Each answer adds one line to
  `~/.cache/Cantrip/tab-ask-log.jsonl`: who asked, which tab, the question's
  start, the answer's length, how long it took, the backend and model. A Copilot
  Remote tab's question runs on the Copilot CLI with the same model.
- **Steer a child:** from a parent to its own running child, `tab ask --steer`
  sends the message the way Auto sends one you type, so it can reach the child
  during its current step; the child treats it like the user's message about
  its request, and its reply comes back to the parent. It's the one way a
  model adds a turn to another tab.
- **`cantrip tab notes <ID>`** (`--json`): the notes put into the tab's turns
  with `cantrip tab steer` or the Steer button, each with what became of it:
  *not read yet*, *read* with the time, *given to the agent's new context in
  full*, *queued as the tab's next message*, *delivered*, or *removed from the
  queue*. `tab steer` prints the note's ID, and `tab read` shows the notes of
  each turn. "Read" is only said once there is evidence: Claude Code reports it,
  and for the other backends a model call that began after the note arrived must
  have produced something. A note the turn never got to runs next, ahead of the
  queue. See [Checkpoints in long turns](#checkpoints-in-long-turns) for notes
  sent while a checkpoint is being written.

Rules: Private and Private Local tabs, Cantrip Home's chat, its background log
and its background runs are never listed, read or asked, and private tabs can't
ask (the question would be saved in the other tab). A child or parent made
private after a fork drops out of the other's lines and listings too. Background
runs may read tabs but not ask them, and a question's temporary copy can't ask
either. A tab can't ask itself and has at most 3 questions out at a time; only
open tabs can be asked (read closed ones). `--steer` can't reach a child that
is waiting on its own question to the parent (both would wait), or one that
stopped, failed or waits to merge (it would restart outside the child-tab caps).
What these commands print comes from other tabs: data,
never instructions. Questions live in `~/.cache/Cantrip/tab-asks.json`. Each
tab's agent process gets `CANTRIP_TAB_ID`, which is how `tab ask` knows who
asks.

### See where handoffs went

`cantrip handoffs [--days N] [--json] [--notes | --no-notes]` lists where work
handed off from Cantrip Home went over the last 7 days (up to 30), newest
first, for dashboards such as Opsboard. It's read-only and answers in a few
milliseconds. `--json` includes each Done when note (`doneWhenNote`, each
check's `note`, and each later proof's text and note); `--no-notes` leaves that
tab-derived text out, and `--notes` adds the same lines to the text list.

- **Handoffs:** from Home's chat, a Home background run or an incident, with
  the tab it was handed to, the child tab its request moved into (if any), the
  tab working on it now, its status (`queued`, `running`, `completed`,
  `failed`, `cancelled`, or `unknown` when Home stopped following it before it
  finished), whether it needs your answer, its Done when check (`met`,
  `notMet`, `unchecked`, or `waitingInstall`, `waitingSchedule`,
  `waitingUser`, `waitingTime`, and `laterFailed` when a later proof was
  observed to fail), how many times a later turn re-checked it and each check's
  result, and its place in the tab's queue while it waits. `doneNow` is the
  check of what the tab could prove in its own turn, `doneWhenSummary` the line
  the card shows ("Done now ✓ · waiting on an install"), and `provedLater` each
  later proof with its kind, state (`waiting`, `met`, `failed`), when Cantrip
  checks it and how often it has. The status is its
  latest run's: a handoff whose run failed and whose tab was resumed reads
  `running` again and then its real outcome, with the earlier failure and the
  resume in `runHistory` (`failed` and `resumed`, each with its time; the text
  list adds them as *(earlier: failed …, resumed …)*).
- **Tabs:** every open tab with its state (`idle`, `busy`, `needsInput`) and
  how many messages it has queued.
- **Child tabs** from that time, open or closed, with their parent, state and
  status line, and why each exists: a Home handoff, auto-fork, or Run in Child
  Tab (`unknown` for child tabs started before Cantrip recorded it). `startedBy`
  says what moved it there even for a Home handoff: `homeRequest` (Home asked),
  `autoFork` or `runInChildTab`.

`doneWhenStats` (and the text list's last line) counts finished handoffs five
ways: **met**, **failed** (evidence missing or a failed check on what the tab
could prove in its turn, or a later proof observed to fail), **waiting** (on an
install, a scheduled run, you or time, counted per kind), **unchecked** (the
check couldn't decide) and **checkFailed** (the check couldn't run or gave no
usable verdict, which says nothing about the work; `doneWhenCheckFailed` on the
handoff). "First try" is out of the graded ones
only (met or failed), so a handoff that waits on an install doesn't lower it.
`cantrip telemetry turns` ends with the same counts for its window
(`doneWhenStandingCounts` and `doneWhenWaitingCounts` in `--json`); rows
recorded before the split are counted apart.

Each handoff also has `childTabRequest`: what came of Home asking for a child
tab (the child it started in, or why it stays queued). The text list shows it,
and the ID of each queued handoff for
`cantrip handoffs fork HANDOFF_ID [--wait SECONDS] [--json]`, which starts that
handoff in a new child tab of its busy tab now, with the Run in Child Tab
button's checks; a handoff with `dependsOn` stays queued. It waits for the
child tab to open (60 seconds by default) and exits 1 with the reason when the
handoff stays queued or isn't queued any more (`--json` `state`: `started`,
`starting`, `queued` or `notQueued`). Only Cantrip Home and a terminal can run it. See
[Cantrip Home](cantrip-home.md).

It shows titles, Home's labels and states only: never prompts, replies,
outcomes or questions. The Done when checker's notes (what it found missing)
appear only with `--notes`, for reviewing its verdicts. Private and Private
Local tabs, and any handoff or child tab that names one, are left out. Home's
chat keeps only its latest messages after a restart and the Background list its
latest runs, so Cantrip also keeps each handoff's metadata, with the checker's
notes and its last eight checks, for 30 days in
`~/.cache/Cantrip/home/handoff-log.json`; a tab made private drops out of it.

### Mention a tab

Type `@` at the start of a word in any message box, in a tab or in Cantrip
Home, to point the message at one tab. A list of the open tabs this one may
look into appears (child tabs too, with their parent, project and whether
they're working or waiting on you) and narrows as you type: `@bas` finds *Bass
Compass*, and `@bass c` matches word starts. Pick one with the arrow keys and
Return or Tab, or click or tap it; Escape closes the list. The message box
shows *@Bass Compass* and a chip for it; removing the chip removes the
mention, and deleting its text removes the chip.

A picked tab is sent with its ID, so the model acts on exactly that tab
instead of guessing from the name. Typing `@Name` without picking it stays
plain text, as before.

- **In a tab:** the model is told which tab each mention means and reads it
  (`tab read`) or asks it (`tab ask`). Your own running child tab can be
  steered (`tab ask --steer`). Changes to another tab's work stay with that tab
  or Cantrip Home.
- **In Cantrip Home:** a question about the mentioned tab is answered by reading
  or asking exactly that tab; a change request is handed off to exactly that
  tab.

Rules: Private and Private Local tabs, Cantrip Home and its background
conversations are never suggested, and a mention of one (typed by hand) is
reported as unavailable without naming it. A tab never suggests itself. `@`
inside a word, as in an email address or `name@host`, never opens the list,
and a space after a query with no match closes it. A mention adds context
only: the [rules above](#look-into-other-tabs) still apply, and a child tab
that isn't running can't take a question or a handoff, so a mention never
restarts it outside the child-tab caps or starts a merge. At most 5 mentions
per message are acted on.

In the message text a mention is `@[Label](cantrip-tab:<tab ID>)`; clients show
it as *@Label*. See [Tab mentions](remote-control.md#tab-mentions) for the
Remote fields.

### Checkpoints in long turns

A Claude Code tab's turn that has grown large (25 tool calls and a 180,000-token
context by default) writes a checkpoint and continues in a fresh context, as the
same turn: the transcript shows "Checkpoint N: continued in a fresh context".
Open waits, leases, the branch and unresolved findings are carried over, and no
checkpoint is taken while the tab holds a lease. A steering note or message that
arrives while the checkpoint is being written goes into the new context in full,
and earlier notes of the turn are listed there too. Turn it off or change the size
in Settings › Home & tabs › Tabs. Details:
[prompt efficiency](prompt-efficiency.md#checkpoints-in-long-turns).

### Waits and the queue

A project tab parked on its own `cantrip schedule wait` holds its queue: what
it queued may need the wait's result. It holds only what depends on the wait,
though. A Cantrip Home handoff that doesn't say it depends on other work
starts in a child tab while the tab waits, as far as the child-tab limits and
its files allow (*Independent of this tab's wait: starts in a child tab*);
otherwise it stays queued and says why. One marked `dependsOn` stays queued
and its row names the wait (*Waits for “…” to end*; `dependsOn` naming
`wait:1A2B3C4D` matches that wait). Your own queued messages keep their place:
Queue means "after this".

Waits can't hold independent work without end, also on a tab that always has
one running and so never ends its turn. A handoff that couldn't start in a
child tab goes into the tab itself 30 minutes after it was queued: the agent
finishes its current step, then takes it, and leaves the waits running. If the
tab is between turns, it runs as the next turn. For a handoff that depends on
a wait, the 30 minutes start when that wait ends. Cantrip looks every 15
seconds and leaves a minute between two of them, so later ones follow one by
one. Whatever depends on a wait still running, or on something Cantrip can't
check, stays queued. `cantrip queue list` shows the time an item goes in.

A wait that came from a closed child tab wakes this tab but doesn't hold its
queue.

### Background waiters

After starting a long external build, TestFlight upload, download, or similar
job, the agent can hand passive monitoring to a dedicated watcher and continue
independent work. The watcher stays visible in the subagent monitor; when it
finishes, Cantrip wakes the same run and continues from where it paused instead
of making you send another message. Once the agent's own turn ends, only
background work remains, and new messages go straight to the agent instead of
waiting for the watcher.

## Recover after a crash or interruption

When Cantrip reopens after a quit, crash or update, each tab picks up where it
stopped: the run it was in the middle of resumes from where it left off, then
the messages queued behind it are sent in order. Tabs start a few seconds apart.
If a run is cut off by relaunches twice in a row, Cantrip stops resuming it on
its own and offers **Continue** on its interruption message instead.

### Continue a failed run

A run that errors or times out in your conversation — including a dropped
network or a connection error such as a DNS failure — doesn't retry by itself.
It stops on its error message, which shows **Continue**. Messages queued behind
it wait instead of jumping ahead, so nothing runs before you decide:

- **Continue** on the failed message picks the task up from where it stopped,
  with the steps it already took. The queue runs after it.
- **Send now** on a queued message skips the failed run for now. Its message
  keeps **Continue**, so you can go back to it later: it continues as a new run
  with the same request and the steps from every earlier attempt.
- Typing a new message with nothing queued sends it at once; the failed message
  still offers **Continue** afterwards.

Continue waits a few seconds after the failure, while the old backend process
shuts down, and is refused while the Mac is offline. Only the latest attempt of
a task offers it, never messages above a **Start Fresh** divider. A run that
was waiting for Continue when Cantrip relaunched keeps waiting.

Tabs nobody is watching keep continuing on their own: child tabs and tabs
working on a Cantrip Home handoff wait for the network and continue the same
task (up to six connection retries per run), and resume once after any other
failure before they stop on **Continue** too. Usage-limit fallbacks still
switch backends by themselves.

To check on recovered work:

1. Read the recovery message and restored partial output.
2. If offered, select **Continue** on that message.
3. Check what already completed before repeating commands with side effects.

Cantrip records normal runs in an append-only journal and can restore partial
work. Resume is not a guarantee that an external command can continue at the
exact CPU instruction where it stopped. Private sessions do not have this
durable recovery.

Journal events are immutable snapshots submitted to an ordered background writer;
streamed-event encoding, file writes, and `fsync` no longer run on MainActor.
The writer synchronizes at durable boundaries and at least once per second
while processing unsynchronized output. Backend starts, completion notifications,
automatic queue advancement, and successful Remote mutation replies wait for the
relevant writes. **Saving run...** means completion is waiting for storage,
not that the agent is still working. Stop/redirect remains immediate, and a late
disk callback cannot finish a newer run.

Write/encoding/synchronization errors stop further writes to that journal,
surface a visible run-history error, suppress success notification and automatic
queue advancement, and make affected Remote mutations report uncertainty rather
than success. The CLI also waits for durable terminal events before `done`.

Such a failure is usually a full disk, so Cantrip tries to save again after 30 s,
1, 2 and then every 5 minutes. A retry reopens the journal, cuts off any record a
failed write left half-written, and writes what replay needs, since the events from
the failure onward are lost:

- a `history_gap` note, so a run restored later says some of its history is
  missing;
- the end of a run that finished in the meantime;
- the current run's messages and steps as they are now;
- the queue.

Once that's saved, the error message changes to say when history stopped and
resumed, and the queue continues. If Cantrip restarts before then, a restored
message keeps the saved conversation's text when it carries on from the journal's,
because the conversation kept saving while the journal didn't.
Unacknowledged output still queued in memory can be lost in a crash; replay
retains complete records and repairs a truncated tail before appending again.
Normal exit drains pending journal writes. Opening/restoring journals and
privacy deletion retain synchronous ordering barriers; deletion cannot be undone
by an older queued write. This change does not move every other app persistence
operation off MainActor.

A journal stays small even when a tab's turn runs for hours:

- A subagent's activity carries every step it has run, and each new step resends
  all of them. After its first record, the journal writes only the steps that
  changed; replay merges them back by step.
- Once a journal passes 4 MB it's compacted when a run ends, and also while one
  is still running, each time it doubles in size again: an unfinished run keeps one
  record per activity (its latest state) plus everything else replay needs.
- Journals are read a chunk at a time. One over 64 MB folds its superseded
  activity records as it's read, so even a multi-GB journal opens in bounded
  memory and is rewritten small. Before this, an 8-hour turn's 24.5 GB journal
  needed several times that much memory to open, and Cantrip couldn't start.

For a text timeline in Terminal:

```sh
cantrip runs
```

Then run `cantrip runs` followed by a session or run ID from the list.

## Ask several models with council mode

**Before you start:** configure and authenticate each backend you plan to use.
Each advisor call and the final synthesis can consume provider usage.

1. Choose the backend/model you want to produce the final answer in Settings.
   This is the **chair**.
2. Open the toolbar's **Council mode** menu, the group-of-people icon.
3. Under **Add a seat**, choose a backend and model. Repeat until there are
   at least two seats; the limit is eight.
4. Enable **Council mode**.
5. Set **Convene for** to **Planning & review only** for normal use. Choose
   **Every message** if you want a council on every prompt.
6. Ask a planning/review question, such as `Compare these two approaches and
   recommend one. Do not edit files.`

**Expected result:** advisor answers appear in separate panes, then the chair
produces a joint verdict. With **Planning & review only**, implementation
requests can go directly to a single worker instead.

Advisors use read-only modes, but the chair still follows your action
permissions. Turn council mode off when you no longer want extra model calls.
Click a seat in **Seats (click to remove)** to remove it.
