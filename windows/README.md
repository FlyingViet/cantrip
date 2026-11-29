# ✦ Cantrip for Windows

A Windows-first MVP of [Cantrip](https://github.com/FlyingViet/cantrip):
Spotlight-style local actions plus Claude, GitHub Copilot, or Codex in one
global launcher.

**Looking for instructions rather than development details?** Start with the
[Windows User Guide](../docs/windows.md) for installation, first use, screen
capture, updates, and platform limitations.

## Included

- **Alt+Space** global summon/dismiss shortcut with a clearly reported
  Ctrl+Space fallback when another app already owns it
- Start Menu app discovery, fuzzy search, and launching
- Instant arithmetic and common unit conversions
- Explicit PowerShell commands with `!command`
- Claude Code, GitHub Copilot CLI, and Codex CLI detection
- Streaming process output, cancellation, backend choice, and working directory
- Sanitized GitHub-flavored Markdown responses with fenced code and tables
- Opt-in multi-monitor screen context with removable previews and per-run cleanup
- Opt-in location context, so weather and "near me" answers are for where the PC is
- Weather cards: an Open-Meteo forecast under replies about the weather, drawn from Cantrip's generic card blocks
- A read-only **Cantrip Home** window, paired with your Mac through a `cantrip pair` link:
  Home's conversation, Background runs with their cards and full log (plus each tab's running
  background tasks and the Mac's long jobs, builds and other long work, with their steps), and Tasks with their latest runs,
  workspaces and record cards, and Home's **Views** (a grid of thumbnails, pinned first, above collapsible Tasks; a view's page has **Refresh**, and of its buttons
  only refresh and links, each confirmed first; pin, delete and the other buttons stay in Cantrip Gateway), and
  **Upcoming** above the tasks (everything set to run later, grouped as Next up, Waiting, Repeating and Paused, with
  when each runs in this PC's time; read-only: cancel or pause from Cantrip on your phone or Mac)
- Hash-approved plugins with sandboxed dashboards, bounded data sources, MCP
  injection, and live reload
- Safe-by-default plan mode with an explicit **Allow agent actions** switch
- Tray menu and compact graphite, macOS-inspired keyboard-first launcher

This is the first usable slice, not full parity with the macOS app. File
indexing, persistent sessions, local OpenAI-compatible models, memory,
file attachments, voice, and council mode are follow-up
milestones. Progress and acceptance criteria are tracked in
[`PARITY.md`](PARITY.md).

## Requirements

- Windows 10/11 x64
- Node.js 20.19+
- At least one authenticated backend:
  - [Claude Code](https://docs.anthropic.com/en/docs/claude-code)
  - [GitHub Copilot CLI](https://docs.github.com/en/copilot/how-tos/set-up/install-copilot-cli)
  - [OpenAI Codex CLI](https://github.com/openai/codex)

## Run locally

```powershell
npm install
npm run dev
```

Press **Alt+Space**, type a query, and press Enter. Use Ctrl+Enter to force an
AI prompt when an app suggestion is selected.

If PowerToys Run or another launcher already owns Alt+Space, Cantrip displays a
warning and temporarily uses Ctrl+Space. Disable or change the conflicting
shortcut, then click **Retry Alt+Space** in Cantrip or its tray menu.

Examples:

```text
chrome
142 * 8.5
10 km to miles
!git status
summarize this repository
```

## Settings

Open the **gear** in the bottom-right corner. Settings are applied per backend
and persist across restarts:

| Backend | Model | Reasoning effort | Context |
|---|---|---|---|
| Claude Code | Alias or custom model ID via `--model` | `--effort` | Model-managed; `sonnet[1m]` is offered when entitled |
| GitHub Copilot | Entitled or custom model ID via `--model` | `--reasoning-effort` | Default or `long_context` via `--context` |
| OpenAI Codex | Custom model ID via `--model` | `model_reasoning_effort` config override | Model-managed |

The same panel controls agent actions, panel opacity, launch at login,
automatic CLI updates (**Keep the CLIs up to date**), and shows the active global shortcut. Model availability still depends on the
installed CLI and your provider account.

### Backends

**Settings › Backends** lists Copilot CLI, Claude Code, Antigravity and Codex
(named as on Cantrip's Mac host) with their installed path and version (or "Not installed"),
whether each is signed in (account and sign-in method, never a token), each
Antigravity quota window's use and reset time, the last successful run, the
last sign-in error from a real run, and when each was last checked. The checks
make no model calls and use no quota (`--version`, `claude auth status`,
`codex login status`, Copilot's `.copilot\config.json`, and
`agy -p /usage --output-format json`), each with a time limit; one that is slow
or fails shows **Unknown**, never signed out. They run 20 seconds after launch,
every 30 minutes, right after a run fails with a sign-in error, and on
**Check now**; the last results are kept in the app's data folder so nothing
waits for them.

A backend is only called signed out after a second check a few seconds later
agrees. While it's signed out, its summary reads "Skipped by routing: your
backups run until you sign in.", the backend picker skips it and Cantrip uses
the next available backend as its backup, and one Windows notification says so;
another says when it's back. **Sign in** runs `copilot login --device-code` or
`codex login --device-auth` in the background and shows the link and code
(**Open link**, **Copy code**, **Cancel**); Claude Code (`claude auth login`)
and Antigravity (`agy`) open a terminal window to finish signing in.

**Update now** runs that CLI's own update (`copilot update`, `claude update`,
`codex update` or `agy update`), one CLI at a time and once its backend has no
run going, then checks it like **Check now**; each row says what the last update
did. With **Keep the CLIs up to date** on (Settings › General, on by default),
Cantrip does the same for each installed CLI every 6 hours between 9 AM and 9 PM.
A new version that fails its check (it doesn't answer `--version`, or it signed
you out) raises a notification and isn't tried again on schedule for a day;
unlike the Mac, Cantrip for Windows can't go back to the old version. Each
attempt is logged in `Cantrip.log` (`backend-update:`).

## Screen context

Click **▣** to capture every available display for the next AI prompt. Cantrip
shows removable previews, materializes PNG files only for that run, passes them
through each backend’s supported attachment mechanism, and deletes them on
completion, cancellation, quit, or the next startup after a crash.

## Weather cards

An AI prompt that mentions the weather (weather, forecast, rain, snow, umbrella…)
also asks the model to end its reply with a fenced `weather` block naming the
place. Cantrip hides the block, even while the reply streams, and shows a
forecast card under the reply: the place, now, today's high and low, the next 12
hours and 10 days, the update time and Open-Meteo's attribution.

The card is drawn from Cantrip's generic card blocks (see `docs/cards.md` in the
repository), the same card document the Mac sends to every paired client: a
header with the big temperature, an hourly strip, a 10-day range chart, and a
footer from the card's source (or a "Forecast unavailable" notice). The main process builds the
same document the Mac would, and the launcher draws it block by block
(`src/renderer/cards.ts`), so a new kind of card needs no new drawing code. It
draws header, stat, key-value, strip, chart, list, badge and notice blocks;
maps and images need the Mac, so they're skipped like any block it doesn't know,
and a card with nothing it can draw shows its plain-text fallback. Card text is
only ever set as text, never as HTML, and buttons open only `https`/`http` links.
Cantrip for Windows has no Mac, so it shows no places, link-preview, flight or
tool cards.

The main process fetches the forecast from Open-Meteo (place names through
Open-Meteo's geocoder; only coordinates rounded to about 1 km, no cookies),
reusing a forecast for 10 minutes and a place for a day; no key or account is needed. A block without a
place uses this PC's location while **Settings → Location** is on. When there's
no place, the place can't be found or Open-Meteo can't be reached, the card says
**Forecast unavailable** and why; it never shows numbers the model wrote.
Temperatures are °F in the US and °C elsewhere.

## Location

**Settings → Location → Share location with prompts** (off by default) adds this
PC's location to each AI prompt, so "what's the weather today" or "coffee near
me" is answered for where the PC is, and the reply names the place. The launcher
reads the Windows Location service only when you send a prompt and reuses one
reading for up to 15 minutes. It's rounded to about 1 km (0.01°) unless
**Precise location** is on, and goes with the time zone. The main process checks
it again and adds it as a note to that prompt only. It isn't saved, and `!` shell
commands never get it. If Windows blocks it, turn on **Settings › Privacy &
security › Location** for desktop apps.

## Plugins

Open **◈ → Settings → Plugins** to open the plugin folder, rescan, review exact
declarations, approve, enable, and launch dashboards. Windows uses the same
manifest schema as macOS. See [`PLUGINS.md`](PLUGINS.md) and the installable
`..\Examples\plugins\hello-dashboard` sample.

## Validate and package

```powershell
npm test
npm run typecheck
npm run build
npm run package:win
```

The installer is written to `release/`.

Local builds are unsigned, so Windows SmartScreen may warn on first launch.
Production distribution should use an Authenticode code-signing certificate.

## In-app updates

Version 0.2.0 and later include **Settings → Updates** and matching tray
actions. Install the current release once; later versions can be checked,
downloaded, and installed with a restart from inside Cantrip.

Updates are distributed from releases in `FlyingViet/cantrip`, which also
holds the Mac host's releases. Windows releases are tagged
`windows-v<version>`, matching `windows\package.json`; plain `v<version>` tags
are the Mac host's and don't build Windows. The app finds the newest
`windows-v*` release itself (the repository's **Latest** release is the
host's) and updates from its `latest.yml`. To publish:

```powershell
cd windows
npm version 0.4.0 --no-git-tag-version
cd ..
git add .
git commit -m "Windows 0.4.0"
git tag windows-v0.4.0
git push origin main windows-v0.4.0
```

`..\.github\workflows\release-windows.yml` runs the tests and packages the
NSIS installer on every change under `windows\`, keeping the installer as a
workflow artifact for 7 days. On a `windows-v*` tag it also checks the tag
against `package.json` and publishes `Cantrip-Setup-<version>.exe`, its
blockmap and `latest.yml` as **Cantrip for Windows <version>**, without
taking **Latest** from the host. To publish again from an existing tag, run the
workflow from that tag with **publish** on; that replaces the release's
files. Code-sign production releases
before sharing broadly; the updater works unsigned for local testing, but
signing is needed for a smooth SmartScreen experience.

## Safety

The renderer has no Node.js access. OS and process operations live in the main
process behind validated IPC. AI backends start in plan/read-only mode. Turning
on **Allow agent actions** grants the selected CLI its autonomous action mode;
only enable it in directories you trust.
