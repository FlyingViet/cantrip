# Cluster

Cantrip runs on one device by default, and nothing on this page changes that. A single device
has no cluster file, no extra process and no extra port; `/health` only gains `"protocol": 1`.
The design is [distributed-control-plane.md](distributed-control-plane.md); this page is what
phases 1 and 2 (tabs on another device) ship.

## See where you are

```
cantrip cluster status          # one device: "One device · <name> holds every role · protocol 1"
cantrip cluster status --json
```

With a cluster it lists each device with its roles, state, protocol, load, capabilities, probe
and sign-ins, then when it last reported, pending join requests, secret names (never values), leases and deploy holds.

A device that hasn't reported for a minute shows as **not reporting** with the time of its last report, here and on every
Devices page, and as `ready` again with its next report. A device you cordoned or drained keeps that state. The JSON has
`state` (`not-reporting`), `reporting`, `lastReportAt` (milliseconds) and `lastReport` for each device. On a member, the
main device shows as not reporting after three minutes.

## Add a device

### At home: adopt it

1. On the new device open Cantrip and choose **Get This Device Adopted…** (first run, or
   Settings › Devices) and confirm with Touch ID, your password or Windows Hello. It shows
   *Ready to adopt* and a six-digit code.
   Not in front of it? In Cantrip on an iPhone or iPad paired with the new device, open
   Settings › Devices › **Get This Device Adopted…** and confirm with Face ID or Touch ID. The code
   shows there instead.
2. On your main device, or an iPhone, iPad or Mac paired with it, open
   Settings › Devices. The new device appears under **Add a device** within about 20 seconds;
   **Find a Device to Adopt** looks right away.
3. Tap **Adopt**, type the code and confirm with Face ID, Touch ID, your password or Windows
   Hello. The new device then says it joined.

The new and the main device have to be on the same network. You don't: a paired iPhone or iPad
does all of this from anywhere. Both devices need Tailscale, because that is how they talk afterwards; the main one needs
Tailscale Serve on.

- The new device offers itself only on Wi-Fi and Ethernet, and only to a device on the same
  network. While it does, Settings › Devices says so and has **Stop Offering This Device**, also on
  a paired phone. It stops when its window closes, and by itself after 15 minutes.
- The code changes every five minutes and after three wrong tries; ten wrong tries stop the
  offer. It is never logged, in the settings API or in a screen capture. The one place it is sent
  is an iPhone or iPad that proved itself, encrypted for that phone.
- A device already in a cluster can't be adopted. One that left can be again only after you
  choose **Allow Adopting This Device** on that device. **Don't Allow Adopting This Device**
  turns it off for good.
- Agents, Windows and Mac clients and the browser can't get the code; agents can't adopt either.
- A phone that has never approved anything has to be set up once
  ([below](#let-a-phone-approve)).

### Away from home, or a Linux box: ask to join

1. On the new device, ask to join. It shows a six-digit code and waits for the answer.
   - A Mac or PC running Cantrip: `cantrip cluster join https://<coordinator>`.
   - A Linux box or NAS: run `cantrip-member` (below).
2. Approve it once, in any of these places:
   - **A paired iPhone, iPad or Mac:** Settings › Devices shows the request at the top. Tap
     **Approve**, type the code and confirm with Face ID, Touch ID or your password.
   - **Cantrip on the coordinator itself:** the same button; the Mac asks for Touch ID or your
     password, a PC for Windows Hello.
   - **A terminal you are sitting at on the coordinator:** `cantrip cluster approve REQUEST_ID`.

Agents, hooks, `cantrip secret run`, remote sessions and the browser can't approve or remove a
device, adopt one or make a recovery key. The new device is refused if the approval is expired, replayed,
signed by a removed or revoked key, widens the roles it asked for, or carries the wrong code
(three tries).

### Let a phone approve

On the phone: Settings › Devices › **Use This Device to Approve…**. It makes a P-256 key in the
Secure Enclave, used only after Face ID or Touch ID, and sends the public half.

- **The first iPhone or iPad, while the coordinator is still alone:** it can approve right away,
  from any network. Apple's App Attest shows the coordinator that it is the real Cantrip app on a
  real iPhone, which no agent can imitate.
- **Any later one, a Mac, or a phone that can't prove that:** confirm it once in Cantrip on the
  coordinator and check that both show the same key. Until then its approval buttons stay locked
  and say why. This also goes for a phone whose app was removed or whose Face ID was set up again.

The coordinator can stop a phone from approving at any time. Who may approve from where, and what
this leaves open, is in the [design](distributed-control-plane.md#102-trust). The Home window inside
Cantrip.app has no key of its own: it approves for its own Mac, through that Mac's check.

### Action cards

An action card (send this email, restart that service, approve these merge checks) runs nothing until you approve it.
What counts as you:

- **An iPhone or iPad that can approve**, from any network: Face ID or Touch ID, then its key signs this card, its
  revision and what it said on the phone for this Mac, and Apple vouches that Cantrip did it. This works without a cluster and on a
  member too. If the device isn't set up yet, the card offers **Use This Device to Approve**; on a member it says which
  device to do that on.
- **Your Apple Watch**, and **Cantrip on that Mac**.
- **Ask on the Mac Instead** puts the question on the Mac's screen for 90 seconds. The card says that it is waiting,
  and if nobody answered. The Mac keeps working meanwhile. A card too long for a dialog isn't asked there.

Any other client (Familiar, the browser, Windows, another Mac) is told this at once, on the card. A request with
only the pairing token gets that answer and runs nothing.

Everything that waits for you, from Home and every tab, is also first in the Inspector's **Live** pane, with the same card
and buttons as in the chat, on the Mac, iPhone, iPad, Windows and the web:

- questions, permission asks, sign-ins and passwords, also from Home's background runs;
- action cards waiting for approval, newest first;
- child tabs that go no further without you: a merge conflict, a failed or stopped child, an unmerged one, a failed
  pre-merge check, or one kept open because its handoff isn't confirmed. A child Cantrip tries again by itself isn't listed;
- requests for your Muse, and handoffs that ended waiting on you. A handoff has no button to answer with: it leaves when its
  tab's later turns show it is done, or after three days.

An answer there takes the chat card's own route, and the item leaves once it is answered on any device. Nothing is
dismissed for you. The button that opens the pane shows how many things wait for you. A new card notifies your iPhone, iPad, Mac and Windows PC, and the notification opens that card; a child tab's
**Waiting for your approval** opens it too. A private tab's cards are listed only on its own Mac, and its questions nowhere: only the tab list says it waits. Clients read the list
at `GET /api/v1/actions/open` when `approvalsRevision` moves in the tab list; its `prompts` are the ones that
aren't action cards. It never carries a card's one-time approval value. Cancel on a merge-check card means Cantrip won't ask about that version again, and the card says so.

## Devices page

With a cluster, Settings › Macs becomes **Devices** on the Mac, iPhone, iPad, Windows and the
web, drawn from the same manifest: members with roles, state, system, capabilities and backend
sign-ins (each with a **Check**), join requests, cordon, drain, remove, secret names and scopes
with their audit, leases and holds, a page for each [service](#services-that-follow-health), and what still
needs you on each device. The browser shows
it all but never approves.

### Paired devices

In a cluster each phone, tablet and computer gets a key of its own the first time an updated app connects. You don't pair again.
**Settings › Devices › Paired devices** lists them.

- A device that paired with the main device reaches every full member, so it stays connected when another one takes over.
- A device that paired with another member reaches only that member.
- **Remove** ends one device's connections and notifications at once and replaces the pairing token it knew. The others stay connected.
  Cantrip names the devices that were paired with the same code; remove any you don't know. An app that hasn't been opened since the update has no key yet and has to pair again.
- A member that hasn't heard from the main device for five minutes answers only the devices paired with it.

The iPhone and iPad apps, Familiar, the Home window and the Windows app do this by themselves. What to expect when another device takes over:

- The app keeps its tabs open and goes on with the new main device; its connection line then says *through* that device's name.
- A change that may already have reached the old device isn't made again. A message in that state stays in the tab with a note: check the tab, then tap Retry.
- An app only uses a device's HTTPS address, or its encrypted port on the local network.

The browser page goes on with the new main device too, without a reload, when both devices use their Tailscale addresses. It keeps a copy of itself, so a reload also works while the device it came from is away. Its key can't be read out of the browser.

Alerts go on too: the new main device sends them, without a new sign-up on the phone. For that the main device passes [Apple's key](remote-control.md) on, sealed, to the devices that can take over and to no other. A Mac with that key has to have been the main device once since they were added.

When a device stops reporting for 5 minutes, the main device tells you once, with the time of its last report: a notification there and
on your paired iPhone. The next alert about that device comes only after it has reported again. Cantrip restarting or updating
itself raises none unless the device is still away after 15 minutes, and neither does a computer that goes to sleep.
A main device that restarts, or takes over, doesn't repeat what was already told and gives every device those 5 minutes again.

When the main device itself goes quiet, another Mac in the cluster alerts your iPhone, by the same rules: after 5 minutes without an
answer, or 15 after a restart or update it announced (a Mac that restarts or shuts down because someone asked for it counts too), and
never because it went to sleep. It is one alert per outage. A main device that comes and goes is told about once an hour at most, until
it has answered for 10 minutes. One Mac watches at a time, a full member that reports; Windows and Linux members don't.

That Mac sends the alert straight to Apple. It never gets Apple's key for this: the main device gives it the paired iPhones' addresses
and a pass that Apple takes for one hour, renews it every half hour, and the Mac keeps both only in memory. With them it could send
those iPhones any alert of these apps, not only this one, until the pass runs out: one more reason to add only Macs you trust as full
members. If it restarts during the
outage, before it has alerted, no alert is sent. The alert says that this Mac can't hear the main device; that is also so when only the
network between the two is down.

Not yet, and limits:

- The Familiar page in a browser, widgets, Live Activities and the Watch still use the device they were paired with.
- Familiar, the browser page and the Windows app follow a takeover but can't start one.
- An app that hasn't been open since before a device joined doesn't know that device, so it can't follow it. One that
  was closed while you replaced a standby still believes the old one until it hears from the main device.
- An older browser that can't check Ed25519 signatures follows only a device that the main device named while the page was open.
- After **Stop Keeping a Copy…**, that device can no longer take over, but it may have read Apple's push key, and apps
  still accept it as a former stand-in. Remove the device if you don't trust it.
- Every voter, the witness too, holds where alerts go. Without Apple's key, which the witness never gets, that sends nothing.
- A voter that someone tampered with can't change your records or remove or add a device, but it can stop changes or make
  another main device take over. Remove it with `cantrip cluster remove ID --lost`, while the other voters are on: a
  removal is a change too, and needs most of the votes. If it already broke the store on purpose, even that may be
  refused, and Cantrip has no repair for it yet.
- A device that was the main device once still knows the keys your apps use for their connections on the home network. If
  it was stolen and can also redirect traffic there, it could act as such an app. Pair the apps again if you suspect that.
- A main device that runs Windows sends alerts without a badge count.

## Settings scopes

Each setting says where it applies:

| Label | Meaning |
|---|---|
| All devices | Shared: default backends, models, efforts, tiers, smart routing, fallback order. Changed on the coordinator |
| All devices, signed | Allow actions, the agent policy, tool servers, skills and the list of services. They can make code run, so each change carries your signature and every member checks it before using it |
| One device | Paths, ports, startup, build queue: kept on that device. Open them from its page (`?device=ID` on `/api/v1/settings`) |
| Pinned | The memory folder and personal context: they stay on their device, unless [Home is copied](#homes-data-on-every-main-device) to your other ones |

A change made against an older revision gets `409` with the current values; a status line that
merely moved on (memory, last seen) doesn't count as a change.

Approving the first device also brings over what this one already uses, including gate offload
exactly as it was (off stays off). `workers.json` stays. Before anything is shared, credentials
in a tool server are taken out: most servers [stay on the main device](#tool-servers-there) and are called there, and one that
runs on each device lists its credential as a "Needs you" step; servers
the Privacy Gate keeps from cloud runs, connectors and skills that look like they hold a secret
stay home. AI logins are never shared: sign in on each device. A Mac and a PC keep separate agent
policies, because their rules can't express each other; each says so in a "Needs you" step.

## Manage devices

| Command | What it does |
|---|---|
| `cantrip cluster cordon ID` / `uncordon ID` | Stop or resume new work on a device |
| `cantrip cluster auto-place [on\|off]` | Start new tabs on the device with the most room, or say whether that is on. Off by default |
| `cantrip cluster drain ID` | Cordon, bring the tabs that run there home (a working one at its next step), and wait for the rest of its work |
| `cantrip cluster memory [--json]` | What the agents' programs take on this Mac per working tab and its peak swap over 24 hours, against the time when every tab ran here |
| `cantrip cluster remove ID [--lost]` | Revoke its key, raise the membership epoch, reseal secrets without it. A voter loses its vote at once: with three voters, the main device then keeps the records alone until you add another |
| `cantrip cluster recovery-key --out FILE` | Make the offline recovery key (store it off the machine) |
| `cantrip cluster hold add --scope ... --reason R` / `hold lift ID` | Deploy holds for the cluster, one device or the coordinator role |
| `cantrip cluster lease list` | Leases and their generations |
| `cantrip cluster secret` | Secret names, scopes and recipients; values are never printed (`secret put` is on the Windows host's CLI so far) |
| `cantrip cluster service` / `service add NAME ...` / `service remove NAME` | List the services, or draft a change that **Share Changes With All Devices** then approves ([how](#services-that-follow-health)) |
| `cantrip cluster upgrade` / `upgrade status`, `pause`, `resume`, `abort` | Give this Mac's build to the other devices, one at a time ([how](#upgrade-every-device)) |
| `cantrip cluster join ADDRESS` / `leave` | Ask another device's cluster to take this one / erase this device's membership and key; a reply still on its way doesn't bring them back |
| `cantrip cluster migrate --dry-run` | What approving a second device would bring over from `workers.json` (gate offload copied exactly; `workers.json` stays) |

## Run a tab on another device

Once a second Mac is a full member, a tab's menu has **Runs On <device>…** on iPhone, iPad, Duo, the
Home window, Windows and the web page. It lists the devices, and says why one can't take the tab.
Pick one and the tab moves there: usually in a second or two when that device has the project, longer
the first time, because the project is copied. The tab keeps its place in the list, its row says where
it runs, and its next message runs there. Nobody else moves your tabs, except when a device is lost, sleeps or is
drained (below), and new tabs if you turn that on:

What travels: the conversation, the tab's own settings (name, lock, model, permissions, paused queue) and
the Git project as it is now, including changes you haven't committed. The other device uses
the copy of the project it already has, or makes a small clone from the project's remote, and gets commits and changes
that were never pushed straight from this device, never through the remote. Coming home, the changes
land in the folder the tab left if nobody touched it, else in a folder of their own.

What stays:

- Ignored files, and untracked files over 20 MB or that may hold a credential (the tab is told which).
  A changed file that holds a credential, or is named like one (`.env`, a key file), stops the move.
- **A tab that read private data**: Mail, Messages, Calendar, Contacts, a private tool server or a Cantrip
  command that reads them. So do private tabs, Home, its agents, child tabs and Muse. If Cantrip can't
  tell what a tab read, it stays. A calendar event, a file excerpt, a screenshot or text selected in one of
  those apps counts, and so does reading a tab that is private itself. This is checked again while the tab is packed, so no path makes a bundle.
- A tab in a folder that isn't a Git project, unless that is Cantrip's default folder.
- A tab with questions open, a wait, a background agent or open child tabs.

**A tab that is working moves at its next step.** Its turn writes a checkpoint, the same kind it writes when its
context is full, and goes on from it on the other device; nothing it did is run again. Until that step you can call it off: open
**Runs On** again and choose the device it runs on. If it takes longer than
15 minutes to reach a step, or the move fails, the turn goes on where it was. A run or waiting message that this
device never saw doesn't start by itself when the tab comes home: it waits for you.

**What a tab does outside its device is written down first**: a push, a change on GitHub, a deploy, a message, or
a tool that sends or changes something. The main device keeps a hash of it, never the text, and how it ended.
Only the device that runs the tab now may do it. If the main device can't be reached, such an action waits and
the agent is told; reading, building and committing go on. A tab that read private data asks too, and tells
only that it acts. Cantrip's checks before each tool call do this, so
turning the agent policy off also turns it off for backends that then run without those checks.

**New tabs can start on the best device by themselves.** This is off until you choose **Choose a Device for New Tabs**
in Settings › Devices, or run `cantrip cluster auto-place on`. Then the first message you send in a new tab picks the
device with the most free memory and the fewest working tabs; one that already has the project is preferred unless another has much
more room. It needs 2 GB of free memory, a verified sign-in for the tab's backend and, like any move, no benchmark, no
cordon and a connection. The tab says "Choosing a device" for that moment. If the device doesn't get ready within a
minute or refuses, the message runs here as always. Later messages don't choose again; **Runs On** does.

These start here: tabs outside a Git project, private and pinned tabs, a first message with a file, selected text,
a screenshot or a question about where you are, Home, what Home hands off, and child tabs. A tab on another device
can't read this device's private data; start one that needs it as a private tab.

**A device running a benchmark takes no tab.** Cantrip looks for the processes and leases the fleet's
`workers.json` protects (`neverInterruptProcesses`, `gateOffload.protectedProcesses`,
`gateOffload.exclusiveLeases`) and for exclusive cluster leases. The device checks once more itself, so
one that started a moment ago counts. A benchmark on the main device also keeps tabs from coming home.
A benchmark counts for the device it runs on: an `ssh`, `scp`, `rsync` or `cantrip fleet run` line that starts or copies one
elsewhere doesn't mark the device it was typed on. A [service](#services-that-follow-health) doesn't move onto a device that is measuring, nor
onto one that hasn't said yet whether it is. Between two queued runs nothing is running, so hold an exclusive lease for a series.

If the connection drops during a move, the tab runs on exactly one device: before the hand-over the old
one, after it the new one, which settles when it reconnects. Closing a tab that runs elsewhere brings its history home first.

**If a device is lost, its working tabs go on here.** While a device runs a tab, it sends the main device a copy:
when a turn starts and ends, and between steps at most once a minute. When it has been away for three minutes in
the middle of a turn, the tab opens on the main device from the last copy and goes on with the task. The tab says so. Steps the
copy doesn't have are lost here. If not even your last message is in it, the tab asks you to send that again. If the device had pushed, deployed or sent something after the copy, the same action
asks you first. The same goes for a tab that comes back because you removed its device, whichever device did it, and also when the tab has read private data since. The device itself stops when it is back: it starts nothing until the main device says that a tab is
still its own, and keeps what it did in the project at `refs/cantrip/orphan/`. An idle tab waits for its device; choose the main device to
bring it home from its copy. A tab that read private data has no copy and waits: before it
acts outside its device its last copy goes, also one that is still arriving, so the main device can't repeat that. Remove a device
and its tabs reopen as they were when they left. The device stops them when it hears of that, also after a restart, with their waits
and scheduled steps, and nothing their last turn still tries leaves it: no push, deploy, message or changing tool. Until it hears, the main device refuses those.

**Private takes everything back.** Switch a tab that runs elsewhere to Private, and the main device deletes its copy and
what it had kept of the conversation from before the tab left: messages, saved steps, attachments and the tab's name. The list
then says "Private tab". This can't be undone, like the switch on a tab that runs here. If the main device is off, it does so when the two
connect again. If the tab went on here from a copy before that was heard, it turns private here too, and says so. While a tab
is on its way to another device the switch is refused; turn it on when the tab has arrived. A tab that read private data without the switch loses only its copy: what the main device had before stays.

**Closing a laptop's lid hands its working tabs over first.** When macOS says that a device is about to sleep, it
asks the main device to take the tabs that are working there; each goes on here from its next step. macOS waits
about 24 seconds for that. A tab that doesn't get there in time, or a lid closed without a network, is treated like a
lost device: it goes on from its last copy after three minutes. Idle tabs stay and wait for the device.

On the main device such a tab shows wherever its own tabs do: the quick panel, mentions, live status,
`/api/v1/ready`, and `cantrip tab list`, each with the device's name. `cantrip tab read`, `notes`, `ask`, `reply`, `pause`,
`resume`, `model` and `steer` are passed on to it and answered there. The usual rules about who may ask are checked here first,
and that device refuses `read`, `notes`, `ask` and `reply` for a tab that read private data. A question from
another device is answered from the tab's conversation alone: the copy that answers may use no tool, and if it did, its answer is withheld. Its open action cards are in
the Inspector's **Live** pane as "<tab> on <device>", and your approval is checked by the device that would act.

A tab that comes home brings no new rights: it keeps this device's sandbox and check settings, its waiting
messages stay paused until you resume them, and what the other device says about its files is checked
first. One that switched to another project there can't come home, but can be closed. Its work goes back into the folder it
left if that is unchanged and every commit it had is still in the branch. Otherwise, for instance after a commit was amended
there, it opens in a folder of its own on a `cantrip/moved/` branch, and the old folder stays as it is.

While it shares its tabs, the main device notes every five minutes how much memory the agents' programs take there, its
swap, and how many tabs work here and elsewhere: numbers only, kept for 30 days on that Mac. `cantrip cluster memory` sums them up.

The devices talk over one waiting request from the member to the main device, so the member opens no new
port. Each request is signed by the member and each piece of work by the main device.

### Tool servers there

A tool server (MCP) is installed and signed in once, on the main device. A tab on another device calls it
through the main device, over the same signed connection as everything else: only the server's name and its
allowed tools leave, never its files, its command or a credential. If a server repeats one of its own credentials in
an answer, the other device gets `[hidden]` in its place.

| Tool servers | Where they run |
|---|---|
| Most local and remote ones | On the main device, one process each for all agents. `uber` takes one call at a time |
| Xcode, the agents' browser, `rea`, and any server with `"perSession": true` | On each device, one per session, because they act on that device |
| Those the Privacy Gate keeps from cloud runs (by default `personal`, `homelab`, `bitwarden` and `forms`) | On the main device only. Other devices aren't offered them until you share one inside the cluster with `cantrip cluster share-tools personal,homelab`. `bitwarden` and `forms` can't be shared |
| Ones with a credential in their command | On the main device only. Other devices aren't offered them |
| A server the other device has itself under the same name | There. Remove it on that device to use the main device's |
| Servers from `~/.config/cantrip/mcp.json` | On each device, as described below |

The main device checks each call again with its own switches, tool limits, agent policy and hooks, and logs which
device and tab made it. It can't tell which project a call is for, so a tool that any project's rules deny or ask about is refused. A tool that asks for approval each time can't be used from another device: the agent is
told to do that step in a tab on the main device. A pinned tab can call only the private servers you shared; a Private tab
can't call the main device at all. A tab that used a shared private server is pinned to its device from then on, as it would be on the main one.

If the main device can't be reached, the agent gets an error, never an empty result: "notes runs on the main device
(NAME), which can't be reached right now, so nothing was called. Try again when it is back." If the
connection drops during a call, it says that it isn't known whether the call finished.

Limits: the main device takes the other device's word for which tab and which AI make the call, so its log and a
server switched off for one tab rely on that, and it can't see that tab's sandbox or approval mode. Progress notices and changes to a server's tool list don't reach the other device.
A shared server can't put questions to a session, and a slow call can hold up others if the server handles one at
a time. Hiding a credential covers its exact text, not an encoded form. A Windows PC doesn't use the main device's servers yet.

A device that isn't in a cluster starts its tool servers per session, as always.

#### Servers that stay on each device

Paths in a shared server's definition become the other device's: its home folder, and Cantrip's own
`mcp-on-demand`. The servers' programs aren't shared; copy your own ones with

```
Scripts/mcp-copy-servers --dry-run studio spotify rea    # what would be copied
Scripts/mcp-copy-servers studio spotify rea
```

It builds their Python or Node packages there, leaves out ignored files and anything that looks like a
credential, and stops while a benchmark runs. Sign-ins stay yours to do on each device.

### Not yet

A project folder made for a moved tab stays on that device
for a quick return; delete it from `~/.cache/Cantrip/worktrees` when you no longer need it. A Windows host takes no tabs and
gives none away, so it has no automatic choice either.

Home's handoffs and its tab blocks don't reach a tab on another device: they are told which command to use instead.

## Keep a standby

With two always-on computers (Macs or Windows PCs), one can keep a copy of the cluster and take over when you say so. It needs
no third device, no NAS and nothing else installed. Two devices can't do this by themselves: when
they can't reach each other, neither can tell whether the other is off or only cut off, so a person decides.

```
cantrip cluster standby desk-b      # on the main device, at its console: Touch ID or your password
cantrip cluster standby             # how far the copy is
cantrip cluster promote             # on desk-b, when the main device is lost
```

- The copy holds the cluster's records (devices, settings, holds, services) and the conversations of tabs
  that may run on another device. Home's own conversation, tasks and memory are in it only with
  [`home-copy`](#homes-data-on-every-main-device). Private tabs never leave, and secrets that weren't shared with desk-b can't be opened there.
- `promote` is only for a console with its owner there, never for an agent. First make sure the old main
  device is off or can't be reached.
- Or use your iPhone or iPad, if it approves devices for the cluster: open Cantrip Agent while the main device is
  gone, tap the takeover above the chat (also in Settings › Devices) and confirm with Face ID or Touch ID.
- You can also choose or stop a standby in Settings › Devices on the main device itself.
- When you remove a device that could take over, revoke Apple's push key too if the device may be in other hands.
- The other devices look for the new main device after a few missed answers and follow it only when it
  can prove that an owner let it coordinate.
- When the old main device is back it stops coordinating within seconds and joins as the new standby.
  What it changed alone meanwhile is applied nowhere: it keeps that sealed for 30 days.
  `cantrip cluster snapshot` lists it, `snapshot show <id>` says what it was, `snapshot forget <id>` removes it.
- Its tabs go on on the new main device from their last copy. A tab opened alone on the old one stays its own.

- A Windows PC keeps the cluster's records but runs no tabs. If it takes over from a Mac, tabs that ran on
  that Mac wait until the Mac is back; tabs on other Macs go on.
- A Linux member follows the new main device too. One that joined with an older version does after its first
  contact with a main device that has this version.

## Let the devices choose the next main device themselves

With three votes the cluster goes on without you: when the main device is lost, another one takes over, usually
within 15 seconds. Three always-on Macs or PCs are enough. With two, add a **witness**: a small program on a
Raspberry Pi, an old Mac, a PC, a Linux box or a NAS that only votes. Laptops never vote, because they sleep.

```
cantrip cluster voters add desk-b desk-c       # on the main device, at its console
cantrip cluster voters                         # who votes, and whether all of them do
cantrip cluster voters preferred desk-a        # automatic failback once healthy and caught up (`off` disables)
cantrip cluster promote desk-a                 # graceful 3-voter leadership handover (on main device or successor)
cantrip cluster voters add desk-d --replace desk-c
cantrip cluster voters remove desk-c           # with fewer than three, one device keeps the records again
```

- A change counts once most of the voters have it, so nothing that was confirmed is lost. With one voter
  of three gone, everything goes on and the status says *degraded*; replace it, or bring it back. With two gone,
  nothing can change until one is back; running work goes on.
- Two of the voters must be Macs or PCs that run Cantrip. Two voters alone are refused: a majority of two is
  two, so losing either would stop both. Keep a standby instead.
- The voters reach each other on port 7788 with certificates of their own, over Tailscale or your network.
  Each runs the cluster's store, a program that comes with Cantrip. A device that doesn't vote never starts it.
- The first standby chosen this way takes over first. To hand leadership back or to another voting host while
  both are healthy, run `cantrip cluster promote <device>` on the main device or `cantrip cluster promote` on
  the successor itself: it flushes Home's copy, transfers the epoch-fenced coordinator lease and Raft lead
  cleanly, and steps down. Automatic failback returns leadership to the preferred primary (defaulting to the
  founding coordinator; configurable with `cantrip cluster voters preferred <device>|off`) once it stays
  continuously healthy, voting, unheld, and caught up on `home-copy` for 60 seconds (with a 120-second cooldown).
- Tab folders (`tabSections`) replicate across coordinator state and hydrate on takeover without clobbering.
  Tabs pinned to their host stay recorded in the cluster kernel so they remain visible and proxied across
  failover without ever shipping their conversation or workspace off their pinned device.

### The witness

`cantrip-witness` is one file beside its store. It holds the cluster's records: devices, settings, holds, where
tabs run. It never holds a conversation, and it can't open a secret. It uses about 50 MB of memory.

```
CANTRIP_WITNESS_NAME=witness cantrip-witness join https://desk-a.example.ts.net   # shows a code
cantrip cluster approve <request>              # on the main device, at its console
cantrip-witness install                        # start it with the device (systemd, launchd or Task Scheduler)
cantrip cluster voters add desk-b witness      # on the main device
```

In a container (`Witness/Dockerfile`), set `CANTRIP_WITNESS_ADDRESS` to the host's address and port 7788,
because the other voters can't reach the container's own, and `CANTRIP_JOIN_ADDRESS` to the main device.
If the container host doesn't resolve tailnet names via MagicDNS (common on a NAS), add `--add-host` /
`ExtraHosts` (or custom DNS) entries for every device that can become the coordinator — for example both
`desk-a.example.ts.net` and `desk-b.example.ts.net` — so the witness can join and follow a new leader
after a takeover. `Scripts/cluster-store --witness` builds it for Linux, macOS and Windows.

## Home's data on every main device

Without this, a new main device has the cluster's records and the tabs that may move, but not Home: its conversation,
its tasks and lists, and the memory stay on the device that is gone. With it, every device that could become the main one keeps
its own copy of them, so a takeover loses nothing and no single box is their only home. It is off until you turn it on,
and a single device never has it.

### What "private" means here

The owner's rule, in their words: *"when i say private data stays on device, i want it to mean to my local network just not
the public internet"*. So private data may be copied between the devices of your own cluster, over the home network or
Tailscale's encrypted device-to-device link. It never goes to a cloud store, to a public address, or to anything that isn't
a member of the cluster. In practice:

- Only devices you admitted can ask, each with a signature of its own key. Everybody else gets `401`, and a client's
  sign-in token doesn't count.
- A request that came in through a public address (Tailscale Funnel, or a proxy that names one) gets `403`, also from a member,
  and a device neither fetches the copy from nor sends a tab's words to an address outside the home network and Tailscale. The
  private tool servers you share follow the same rule.
- What your AI models see doesn't change: a cloud model gets what it got before.

### What is copied

| Copied | Not copied |
|---|---|
| All conversations but Private ones: Home, Familiar, agents, tabs, and what is queued in them | Private tabs and Private Local |
| Home's tasks, records, artifacts, handoffs, runs, and the lists in its folder: rules, agents, spaces, scheduled steps | Files of the runs themselves, thumbnails, screenshots, the firewall's list, event triggers, the run journal |
| The memory folder with its notes and session logs | Files over 200 MB; `home-copy` lists them |
| | Sign-ins, tokens, keys and `cantrip-secrets`. They are in the Keychain, which isn't read. Something you typed into a conversation or a note is part of it |

- **One writer.** The main device writes; the others receive. There the memory folder is an ordinary folder that agents can read
  but not change; what a tab there says goes to the main device for its daily log. Sending Home a message, changing
  its tasks or its rules on another device answers *"Home is on NAME now"*.
- **No accepted message is lost.** While another device that can open the copy is connected, a message to Home is answered once
  that device has it (`"copied": true`). If none answers within 3 seconds the message is still accepted, with `"copied": false`: it is then
  on this device only until the others are back. A main device that is cut off from the voters takes no messages for Home,
  because another one may have taken over. **That needs three votes.** With only a standby that you promote by hand, a main
  device that is cut off can't know that you did: it goes on alone, each answer with `"copied": false`, until it hears the new one. Then it stops. What it
  took meanwhile isn't merged; it is kept there, and becomes a conversation of its own when that device has Home again. So switch the old one
  off before you promote, or use voters. Memory notes arrive within about 5 seconds, Home's lists within 3 and the other
  files in its folder within 15. A note written in the last seconds before a power cut can be missing.
- **A takeover.** Home stays shut on the new main device until its copy is open there, usually a few seconds. If
  another device has a newer copy, that one is used. What only the new main device had (messages to a Home of its own, notes, lists)
  is kept: messages in a conversation named *Home on NAME until …*, the rest in `home-before` in Cantrip's cluster folder.
  A turn that was running on a device that loses Home is stopped there, and isn't begun again on the new one: ask again. Messages that were
  queued go on, there only. Every model starts a new session with the conversation as its context. Programs the lost device waited for ended with it.
- **A storage-only member**, such as a NAS, keeps the same objects sealed (ChaCha20-Poly1305). The key is sealed to
  each full host and never to it, so it holds no names, text or kinds, only sizes and times. It hands its copy to a
  new main device that lacks one, which takes it only if a main device signed it, every part opens and none is missing. It isn't needed, and it can't take over. When a device is removed, a new key and a new copy begin.
- **Space.** The first copy is about as large as Cantrip's database and the memory folder together, on each device, and the main device
  keeps the same again. When it grows far beyond that, it begins anew.

| Device | What it does |
|---|---|
| Mac | Writes the copy as the main device; receives it and opens it at a takeover as another full host |
| Linux member with the storage role | Keeps it sealed. Without that role, nothing |
| Windows PC | **Gap:** keeps no copy, and as the main device makes none. If a PC takes over, Home stays shut on the Macs until one of them is the main device again, and their copies stay as they are. Prefer a Mac as standby and as first choice among the voters |
| Witness | Only votes; it never holds Home |

### Turn it on

Every step is yours to do, at the main device's own console: they ask for Touch ID or your password, and an agent can't
do them. Below, `desk-a` is the main device now (a Mac mini, say), `desk-b` another always-on Mac (a Mac Studio) and `nas` a
Linux member with the storage role. Use the names `cantrip cluster status` shows.

1. Update Cantrip on every Mac to a build with this feature, the main one last, and the NAS's
   [container image](#linux-member-nas) from the same sources. `cantrip cluster status` on `desk-a` shows each one online.
2. On `desk-a` and `desk-b`, check that there is room: the size of `~/Library/Application Support/Cantrip/state.sqlite`, its `blobs` folder and the memory folder,
   twice over on `desk-a`, once on `desk-b` and `nas`, and 20 GB free after it on the Macs.
3. Choose who takes over, if nobody does yet. Three votes are the better choice for Home: they take over by themselves, and never
   leave two devices with a Home. The NAS can run the [witness](#the-witness) beside the member.

   ```
   cantrip cluster voters add desk-b witness      # three votes
   cantrip cluster standby desk-b                 # or: you promote desk-b by hand, with desk-a switched off
   ```

4. Start the copy, and wait until each device *has everything*:

   ```
   cantrip cluster home-copy on
   cantrip cluster home-copy                      # desk-b: has everything · nas: has everything, sealed: it can't read it
   ```

5. Let tabs on your other devices use the two private tool servers on the main one. They keep running on `desk-a`, with
   their sign-ins there; `bitwarden` and `forms` stay unshared:

   ```
   cantrip cluster share-tools personal,homelab
   ```

   Then choose **Share Changes With All Devices** in Settings › Devices on `desk-a` and confirm it: only then do the others get the two names.
6. Check it. On `desk-a`, write a line into a note in the memory folder; within about 5 seconds, on `desk-b`,
   `grep -r "<the line>" "<its memory folder>"` finds it. `ls -l` shows the files there as read-only. On `desk-b`, ask a tab to
   use `homelab`.
7. If the NAS isn't listed in step 4, it joined without the storage role. Remove it in Settings › Devices, start its container with
   `-e CANTRIP_MEMBER_STORAGE=1`, delete `/data/removed` in its volume, and approve its new request.

To go back: `cantrip cluster home-copy off` deletes the copies on the other devices and leaves their memory folder as it is, writable again;
`cantrip cluster share-tools none`, then **Share Changes With All Devices**, takes the servers back.

### Benchmarks on the device that takes over

Home goes on at once, also while the new main device runs a benchmark; a tab waits until it ends. Which programs are benchmarks is
in the cluster's records, so the new main device knows without a `workers.json` of its own. A benchmark's script asks on its own device:

```
token=$(cantrip cluster measure)          # 3: this is the main device now, don't start
… the measured run …
cantrip cluster measure --since "$token"  # 4: the main device changed meanwhile, measure again
```

What this can't do: a storage-only member that was put back to an older state of itself can offer an old copy, and the new main device
can't tell if nobody else has a newer one.

## Services that follow health

A service is a program that keeps running and answers on a port, such as a builds page. In a cluster it can
move: when its device drains or fails, another one starts it and callers keep the same address.

```
cantrip cluster service add builds --title "Builds" --port 8796 \
  --data folder:~/Sites/example --requires macos -- /usr/bin/python3 ~/bin/server.py --port {port}
```

That only drafts it. **Share Changes With All Devices** in Settings › Devices approves the list, because it makes
programs run on your devices. Stop whatever holds the port first: the address belongs to Cantrip from then on.

- **Address.** `--port` is where callers find it, on the main device's loopback address, wherever it runs. The
  program itself listens on the port it is given as `{port}`. Point Tailscale Serve at the address once.
- **Data.** `none`; `shared:PATH,...` for folders every device already has; `folder:PATH` to copy a folder along;
  or `device:ID` for data that never leaves one device.
- **Needs.** `--requires signing,simulator` and `--ram` limit where it may run. If no device fits, its page says
  *No eligible host* with the reason for each device, and it starts nowhere.

Each service has a page in Settings › Devices on every client: where it runs and may run, its address and data,
and Move, Restart, Stop and Start. The **OpenAI-compatible API** is a service of its own as soon as it is on, and
its settings are on its page; so are those of the **Apple Watch over the internet** route.

Draining a device moves its services first, with a last copy of a folder after the program stopped, so nothing is
lost. A device that stops answering loses its services after about 30 seconds; it stops them itself by then, so
two copies never run. The copy used then is up to five minutes old.

Limits:

- Services run on Macs. A Windows host keeps the list and shows the pages; a Linux member runs none.
- The address is on the main device. While Cantrip restarts there, services pause; if that device itself fails,
  they are gone until it is back.
- The program and its files outside `--data` must already be on each device that may run it.
- In a copied folder, symbolic links and empty folders stay behind.
- Requests up to 32 MB, no WebSockets, and a request body needs a length (a chunked one gets `411`).
- No credentials in `--env`: anything that looks like one is refused.

## Upgrade every device

When the main Mac has a newer build than another Mac, installed or staged, Settings › Devices shows **Upgrade**.
Approving it signs that exact build; `cantrip cluster upgrade` does the same in a terminal, and `--device D` limits it
to one device. The build is copied, not rebuilt, and each device checks the signature and the whole app first.

Devices take turns: the main device is last. Each one stops taking new work, finishes what it is running, restarts
into the new build and is watched: ten minutes for the first, one for the others. If the build ends, doesn't start or
loses something the device could do before, that device goes back to the build it had, the upgrade pauses, and no other
device is touched.

- **Pause** starts no other device. **Resume** goes on, and tries a failed device again. **Stop** leaves each device
  with the build it has; an update that was staged on the main device is staged there again, unless it failed on another.
- A device under a deploy hold, or running a benchmark, is skipped and listed; it gets its turn when the hold lifts.
  So does one that is offline when it is back.
- Two versions next to each other work together. A device two versions away gets no work until it is updated.

Limits:

- Macs only. Update a Windows PC with its own installer and a Linux member by its container image; the page says so,
  and whether the member already has the build.
- While the main device restarts, clients show *Reconnecting*.
- A Mac that restarts in the middle of its trial *and* can't start the new build has to be put back by hand.

## Linux member (NAS)

`cantrip-member` is a small Node program in a container for a Linux box or a NAS running
Docker. It is optional: no layout needs one. It holds its own device key, joins with the same
signed approval, reports a probe (OS, architecture, CPU, RAM, disk, Docker, its build) and its protocol in
`/health`, follows cordon, drain and remove, and receives only secrets scoped to it.
While the coordinator restarts it keeps running and asks again every two seconds.

With the storage role (`CANTRIP_MEMBER_STORAGE=1`) it keeps [Home's copy](#homes-data-on-every-main-device), sealed, once you
turn that on. It needs room for it in its volume and can't read it.

It is a **linux-member**: executor and storage roles only. Private data it could read, signing, notarization,
TestFlight, the simulator, Xcode, GUI sessions and AI sessions never go to it; the registry
strips those capabilities and placement refuses them.

Build it from `Clients/CantripGatewayMac/windows`:

```
npm run build:member                      # dist-member/cantrip-member.cjs
docker build -f member/Dockerfile -t cantrip-member .
```

The first command writes the build's name into the program, from git: `v1.2.3`, or `v1.2.3-4-gabc1234`
between releases. In sources without git, such as a `git archive`, name it yourself, or it stops:
`CANTRIP_MEMBER_BUILD=v1.2.3 npm run build:member`. `cantrip cluster status --json` shows it as the
member's `probe.build`, Settings › Devices as its version, and an upgrade says when the member already has the build.

CI ([cantrip-member.yml](../.github/workflows/cantrip-member.yml)) builds it for amd64 and arm64,
starts each one and keeps both as one OCI artifact. Nothing is published.

Run it with a volume for its key:

```
docker run -d --name cantrip-member -v cantrip-member-data:/data -p 7787:7787 \
  -e CANTRIP_JOIN_ADDRESS=https://<coordinator> -e CANTRIP_MEMBER_STORAGE=1 cantrip-member
docker exec cantrip-member node /opt/cantrip/cantrip-member.cjs probe
```

A container usually can't look up tailnet names, or finds the public address of one. Give it an
`--add-host` (or `ExtraHosts`) entry for every device that can become the coordinator —
`--add-host <coordinator name>.<tailnet>.ts.net:<its tailnet address>` for each (the NAS must be on
the tailnet) — so it can also follow a new leader after a takeover. Check the route before joining:
`/health` over that `https://` address answers with the protocol. After a removal, delete `/data/removed`
in the volume to let it ask again.

The container does not mount the host's Docker socket, so the probe reports Docker as not
mounted by design. When removed it erases its key and does not rejoin on its own.

## One device stays the same

`SingleDeviceSettingsParityXCTests` (Mac) and `tests/single-device-settings-parity.test.ts`
(Windows) compare the Settings of a host without a cluster with a recording from v1.1.39. The one
addition they allow is the **Add a device** section, whose fields they pin. An added
"Cluster name" field, or another field in that section, fails both. Record again only when a setting changes on purpose; for Windows,
from a checkout of the release:
`CANTRIP_PARITY_RELEASE=vX.Y.Z CANTRIP_PARITY_RECORD=<that checkout>/src/main/host/hostConfig.ts npx vitest run tests/single-device-settings-parity.test.ts`.

## Try it without touching a live host

`Clients/CantripGatewayMac/windows/tests/clusterDemoHost.ts` starts a throwaway cluster on this computer: two
devices, a third asking to join and one showing *Ready to adopt*; and, for a simulator that stands in for a
phone Apple vouches for, a main device with no cluster yet and a new device whose code nobody can see. `CantripClusterDevicesUITests` (iPhone, iPad and Duo simulators) and
`ClusterDevicesMacRenderTests` enrol, get a wrong code refused, approve and take screenshots against it.

`ClusterTwoDevicesXCTests` starts two Mac hosts as two processes, each with its own home, and moves test
tabs between them with scripted replies. `ClusterServicesTwoDevicesXCTests` does the same with services.
`ClusterHomeCopyTwoDevicesXCTests` adds the real Linux member with the storage role, kills the main device and looks for Home's
conversation and memory on the new one; it needs Node.js and `npm ci` in `Clients/CantripGatewayMac/windows`.
`ClusterVotersTwoDevicesXCTests` adds a real witness and loses the main device; it needs
`eval "$(Scripts/cluster-store --env)"` first. `Scripts/cluster-kill-lab` kills the main device of a throwaway
cluster 20 times while it writes and measures how long each takeover takes; its third layout, a pair, promotes the standby by hand after each kill. With `CANTRIP_KILL_LAB_CLIENTS=<folder>` a
real browser, the Windows app's router and the apps' test hosts follow along, and it measures when each is served again.
`ClusterUpgradeRolloutXCTests` upgrades three such
hosts with real app bundles, good and bad; `CANTRIP_UPGRADE_DEMO=<file> swift test --filter UpgradeDemoHost` keeps an open
upgrade for `testAnUpgradeIsPausedGoesOnAndIsStopped`. `Scripts/cluster-contract-replay macos` (or `windows`) checks this
checkout against the previous release, both ways.
`CANTRIP_SERVICE_DEMO=<file> swift test --filter ServiceDemoHost` keeps two such hosts and one service running for
`CantripClusterDevicesUITests.testAServiceMovesFromItsOwnPage`.

## Limits in phase 1

- The Mac host doesn't check a joining device's Tailscale identity yet, so every join needs the code.
- Adopting on a Windows PC works through physical network adapters only. If its network runs through a
  Hyper-V virtual switch, or the PC has no Windows Hello, use `cantrip cluster join`.
- App Attest hasn't been tried on a real iPhone yet, and needs an iOS version that says how the app was
  installed. A phone that can't prove itself is told so and uses the device's own screen.
- A Tailscale subnet router or a VPN that rewrites addresses can make a distant device look local. The code
  and your approval still protect the new device.
- A Windows host keeps no copy of [Home's data](#homes-data-on-every-main-device), and makes none as the main device.
- A Windows host lists a shared tool server that runs over a URL but doesn't install it, and doesn't use the ones that
  run on the main device.
- The device key is in the Keychain on a Mac, in Windows Credential Manager on a PC and in a
  user-only file on a Linux member.
