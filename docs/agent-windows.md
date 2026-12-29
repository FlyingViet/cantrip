# Background windows

Agents can use Mac apps such as Notes, Calendar or Calculator in a window of their own, behind
yours. Your screen, pointer and keyboard stay yours, and you can watch, bring forward or stop each
window at any time, from the Mac or a paired device.

It is **off by default** and works on Macs only.

## Turn it on

1. On the Mac, open Cantrip's settings, **View Mac**, and turn on **Let agents use Mac apps in
   background windows**. It can only be turned on at the Mac itself, not from a paired device.
2. Cantrip needs **Accessibility** (to read and use a window) and **Screen Recording** (to show
   you its picture). The same section has buttons for both.
3. Start a new turn in a tab and ask, for example: "Open Notes and find my packing list."

An agent that was already running gets the tools after its backend next starts.

## Watch, switch and stop

| Where | How |
|---|---|
| Mac, menu bar | The background windows item: **Show**, **Stop Using**, **Stop All** |
| Cantrip Home window | **Windows** in the toolbar while there are any, or **More > Background Windows…** |
| iPhone and iPad (Cantrip Agent) | The strip above the message box, or **Settings > About & Updates > Background Windows** |
| Cantrip Gateway for Windows | The windows button in the toolbar |

The screen shows each window live, about once a second, with its app, its tab and what the agent did
last. Select one to see it larger.

- **Show on Mac** brings the window to the front. From then on it is treated as yours too: the
  agent asks before it changes text there, and never closes it.
- **Open Tab** goes to the conversation that uses it. It says **Answer in Tab** while the agent waits
  for you.
- **Stop** takes the window from the agent at once, including an action that was waiting for your
  answer or for its turn. The window itself stays open.

The page built into Cantrip's web remote doesn't have this screen yet.

## What an agent can do without asking

Opening an app always asks. After that, only moving around goes ahead by itself: selecting a row,
switching tabs, opening a disclosure triangle, a short list of buttons such as Back and Today,
Calculator's buttons, and typing into an empty field, or one the agent filled, in a window it opened
itself. A window that an app brings back when it starts can hold your unfinished work, so typing there asks.

**Everything else asks each time**, and the card names the app, the window and the exact button or
text, with what is selected and filled in there: "Delete" says which note. "Act on my behalf", hooks
and earlier approvals never answer it. If the control, the selection or a filled field changed while
the question was open, nothing is done.

An agent can never:

- use a browser (it has [its own](extensions-and-skills.md)), a terminal, a code editor, Finder, System
  Settings, a password manager, iPhone Mirroring, or Cantrip itself
- type in a password field, or share a picture of a window that shows one
- open menus, drag, or use anything that needs the real pointer
- use a window while the Mac is locked

At most six windows are open at once, each for one tab. One that isn't used for 30 minutes leaves the
list. Only a tab you are working in can use them: not Home's scheduled runs, Private Local tabs,
Familiar, or a run that the Privacy Gate keeps from private data.

## Privacy

What a window shows goes to the agent's AI model, like anything else it reads. Text that looks like a
password or key is taken out first; a picture can't be cleaned that way. Pictures aren't saved, and
Cantrip's log keeps the app and the kind of control, never what a window showed.

Anyone with the pairing token can see these pictures while the feature is on, as with View Mac.

## Limits

- Some apps have only one window. Then the agent shares yours, and the screen says so.
- Some apps come to the front when they open; Cantrip puts your app back in front.
- Apps that don't describe their controls to macOS can only be looked at.
- Two agents can't use the same window at once.

## For developers

The rules are in `Sources/Cantrip/AgentWindows.swift`, macOS is behind `AgentWindowDriver.swift`, and
agents get the `cantrip_windows` tools from `AgentWindowsMCP.swift`. Paired clients use:

| Request | Answer |
|---|---|
| `GET /api/v1/agent-windows` | `enabled`, `problem` and `windows` |
| `GET /api/v1/agent-windows/{id}/picture` | `jpeg` (base64), `width`, `height` |
| `POST /api/v1/agent-windows/{id}/show` | the list again |
| `POST /api/v1/agent-windows/{id}/stop`, `POST /api/v1/agent-windows/stop` | the list again |

There is no route that opens a window, acts in one or turns the feature on. The tab list carries
`agentWindows`, the number in use.

Tests: `Scripts/with-temp-home swift test -j 4 --filter AgentWindowsXCTests`. With
`CANTRIP_AGENT_WINDOWS_LIVE=1` on an unlocked Mac it also works in the real Calculator and an empty
TextEdit document, and checks that the pointer and the front app didn't change.
