# ✦ Cantrip

<img src="Resources/Cantrip.svg" width="112" alt="Cantrip: a pearl-violet C casting a golden spark" />

**One calm workspace for your AI assistants across Mac, iPhone, iPad, Apple Watch, Windows, and the web.**

Ask everyday questions, run scheduled briefings and trackers, create offline interactive mini-apps, or manage coding projects on your computer and check in from your phone, tablet, or watch. Cantrip works with the AI tools you already use — **Claude Code**, **GitHub Copilot**, **OpenAI Codex**, **Google Antigravity**, other compatible coding CLIs, or a free local model on your machine — with approval controls for risky actions and privacy routing for personal context.

> **Bring your own AI:** Cantrip is free and runs on your own computer. Connect any one AI account or local model; your provider's usage limits, privacy policy, and billing still apply.

**[User Guide](docs/README.md)** ·
[Mac setup](docs/getting-started-macos.md) ·
[Windows setup](docs/windows.md) ·
[Remote & Phone](docs/remote-control.md) ·
[Spaces & Familiar](docs/spaces-and-familiar.md) ·
[Privacy & safety](docs/privacy-and-memory.md)

---

<p align="center">
  <img src="docs/images/cantrip-macos-home.png" width="880" alt="Cantrip Home Window on macOS showing the sidebar with active project tabs, a live Friday Release Status card, a Portland Weekend Space launcher, and the Live Inspector with a merge-check approval card" />
  <br />
  <sub><strong>Cantrip Home Window (macOS 26+)</strong> — chat, live status cards, one-tap Spaces, project tabs, and approval cards in one window (macOS 14–25 uses the quick launcher panel)</sub>
</p>

<table>
  <tr>
    <td align="center" width="33%">
      <img src="docs/images/cantrip-ios-home.png" width="265" alt="Cantrip Agent on iPhone showing Cantrip Home with a live Friday Release Status card and Open Portland Weekend Space button" />
      <br />
      <sub><strong>Cantrip Agent (iPhone)</strong><br />Live cards, Spaces &amp; project tabs</sub>
    </td>
    <td align="center" width="33%">
      <img src="docs/images/familiar-ios-home.png" width="265" alt="Familiar on iPhone showing the Daylight home screen with pending suggestions, daily trackers, Talk to Pip, and this week's calendar" />
      <br />
      <sub><strong>Familiar (iPhone)</strong><br />Daily trackers, calendar &amp; chat</sub>
    </td>
    <td align="center" width="33%">
      <img src="docs/images/familiar-ios-suggestions.png" width="265" alt="Familiar Proactive Suggestions on iPhone showing an expanded travel packing suggestion with a Yes, do it button and edit, snooze, and dismiss icon buttons" />
      <br />
      <sub><strong>Proactive Suggestions</strong><br />Review &amp; approve before anything runs</sub>
    </td>
  </tr>
</table>

<table>
  <tr>
    <td align="center" width="60%">
      <img src="docs/images/cantrip-ipad-space.png" width="460" alt="Interactive Portland Weekend Space running inside Cantrip Agent on iPad with forecast stats, a 2-day itinerary, and a packing checklist" />
      <br />
      <sub><strong>Interactive Spaces (iPad)</strong> — offline mini-apps your assistant builds on demand and syncs across devices</sub>
    </td>
    <td align="center" width="40%">
      <img src="docs/images/cantrip-watch-voice.png" width="155" alt="Cantrip Apple Watch app showing the animated mascot speaking in full-duplex voice mode" />
      &nbsp;
      <img src="docs/images/cantrip-watch-weather.png" width="155" alt="Cantrip Apple Watch app showing a live Weather Surface during a voice call" />
      <br />
      <sub><strong>Apple Watch</strong> — hands-free full-duplex voice &amp; live Watch Surfaces</sub>
    </td>
  </tr>
</table>

## Quick start

### Mac (macOS 14+; Home Window requires macOS 26+)

**Option 1 — Homebrew (recommended):**

```sh
brew tap FlyingViet/cantrip https://github.com/FlyingViet/cantrip
brew install --cask cantrip
```

**Option 2 — Direct download:** Download **Cantrip-1.1.49.dmg** (or the newest release) from [Releases](https://github.com/FlyingViet/cantrip/releases/latest), drag **Cantrip** to **Applications**, and open it.

On first launch, follow the **3-step Setup Wizard** (about a minute if one AI backend is already signed in):
1. **Pick one AI backend** — Cantrip detects any backend CLI or local model already installed and shows sign-in steps if needed.
2. **Choose a safe starter preset** — Personal Assistant, Coding Harness, or Both (all with conservative permissions by default).
3. **Optional phone pairing** — skip for now to start right away on your Mac, or turn on Remote Control and scan the 5-minute single-use pairing QR code to pair your iPhone, iPad, or Apple Watch.

Press **`⌥Space`** anytime to ask a question or open Cantrip. See [Mac setup](docs/getting-started-macos.md) (including building from source with `./install.sh`).

### Windows (Windows 10/11)

Download `Cantrip-Setup-<version>-x64.exe` from the newest `windows-v*` entry on [Releases](https://github.com/FlyingViet/cantrip/releases), run the installer, and press **`Alt+Space`**. It works both as a standalone Windows host ("This PC") and as a remote client for paired Macs or PCs. See [Windows setup](docs/windows.md).

### iPhone, iPad, Apple Watch & Web

1. On your Mac or Windows PC, open **Settings → Devices** and turn on **Remote Control**.
2. Show the pairing QR code in **Settings → Devices** (or run `cantrip pair` in your own Terminal).
3. Scan it in **Cantrip Agent** or **Familiar**, or open the web link on your local network or Tailscale. See [Remote control](docs/remote-control.md).

## Set up Cantrip with your AI agent

Already use an AI assistant (Claude Code, GitHub Copilot, Codex, ChatGPT, or another agent)? Copy and paste this prompt so it can walk you through installing and configuring Cantrip safely, one step at a time:

```text
Help me install and set up Cantrip (https://github.com/FlyingViet/cantrip) on this computer.
I want clear, plain-English steps with no jargon.

Rules for helping me:
- Explain each step briefly and ask for my OK before running any command, installing software, or changing permissions.
- Keep safe defaults: leave "Act on my behalf", permission bypasses, and Remote Control OFF unless I ask to turn them on.
- Never print, log, read, or ask me to paste passwords, API keys, pairing links, or tokens.
- Never run `cantrip pair` (including `--json` or `--legacy-token`) or `cantrip doctor` yourself — tell me when to run them in my own Terminal outside this chat so pairing credentials and network details never enter your transcript.

Walk me through these steps in order:
1. Check my OS (macOS or Windows) and tell me what prerequisites are missing (for example, Homebrew or Xcode Command Line Tools on Mac).
2. Help me install Cantrip:
   - On Mac: prefer `brew tap FlyingViet/cantrip https://github.com/FlyingViet/cantrip && brew install --cask cantrip`, or guide me to download the latest notarized DMG from GitHub Releases.
   - On Windows: guide me to download the latest `Cantrip-Setup-*-x64.exe` from the newest `windows-v*` GitHub Release.
3. Check whether I already have one working AI backend (`claude`, `copilot`, `codex`, `agy`, or a local model server like Ollama). I only need one — if none are ready, ask which I prefer and help me install and sign in to just that one.
4. Walk me through Cantrip's 3-step Setup Wizard (connecting my backend, choosing Personal Assistant / Coding Harness / Both with conservative defaults, and skipping or enabling phone pairing).
5. Ask if I want to pair an iPhone, iPad, or Apple Watch. If yes, guide me to turn on Remote Control in Settings → Devices and view the pairing QR code myself (never run `cantrip pair` inside this chat).
6. Ask me to run `cantrip doctor` (Mac) or `cantrip status` (Windows) in my own Terminal and share only any warnings I want explained (redacting personal URLs/paths), then help me send one harmless test question in Cantrip to confirm everything works.
```

## What Cantrip does

- **Cantrip Home, trackers & interactive Spaces:** One permanent assistant for everyday questions, scheduled daily briefings, structured trackers, and live cards (weather, places with maps, build progress, status boards). Ask Home to create an **interactive Space** — like a trip itinerary, packing checklist, or release board — that works offline and syncs across your Mac, iPhone, and iPad. [Cantrip Home](docs/cantrip-home.md) · [Spaces & Familiar](docs/spaces-and-familiar.md)
- **Project tabs, parallel child tabs & diff approvals:** Keep each project in its own tab with its own folder, terminal, and crash-safe history. When a tab is busy, Cantrip can split independent tasks into parallel **child tabs** on separate branches, run your checks, and pause on clear **diff and merge approval cards** before changes land. [Sessions & child tabs](docs/sessions-and-council.md)
- **Bring any AI backend, with smart routing & fallback:** Works with **Claude Code**, **GitHub Copilot**, **OpenAI Codex**, **Google Antigravity**, other compatible coding CLIs, and local model servers (like Ollama or any OpenAI-compatible local server). Switch backends mid-chat, pick Fast / Standard / Deep tiers, let smart routing and fallback handle rate limits, or open a **Private Local** tab that stays off the cloud. [Backends](docs/backends.md)
- **All your devices, Familiar & hands-free voice:** Use the quick launcher (`⌥Space` on Mac, `Alt+Space` on Windows) or full 3-column Home Window on desktop, then pick up on **Cantrip Agent** (iPhone, iPhone Duo, iPad, Apple Watch), **Familiar** (daily trackers, calendar, and proactive suggestions), or any web browser. Talk hands-free with full-duplex voice and live visual cards — plus optional **Phonon** on-device neural reply voice on Apple Silicon. [Remote control](docs/remote-control.md) · [Voice](docs/reply-voice-evaluation.md)
- **Local-first safety & optional power features:** Files, skills, and Markdown memory stay on your computer; **Act on my behalf** and **Remote Control** start **off**; sensitive actions require your approval on Mac, Apple Watch, or iPhone/iPad with Face ID or Touch ID. When you want more, turn on optional **background Mac app windows** (agents work in apps like Notes or Calendar behind yours while every meaningful click asks first) or link extra Macs, Windows PCs, or a Linux box into a **multi-device cluster** for remote tabs, shared tool servers, and automatic Cantrip Home failover. [Privacy & safety](docs/privacy-and-memory.md) · [Background windows](docs/agent-windows.md) · [Cluster](docs/cluster.md)

## Apps at a glance

| App | Platform | What it is | Source |
|---|---|---|---|
| **Cantrip** | macOS 14+ (Home Window: macOS 26+) | Local host, `⌥Space` launcher & embedded Home Window | [`Sources/Cantrip/`](Sources/Cantrip/) · [`Clients/CantripGatewayMac/`](Clients/CantripGatewayMac/) |
| **Cantrip for Windows** | Windows 10/11 x64 | Local Windows host + remote client (`Alt+Space`) | [`Clients/CantripGatewayMac/windows/`](Clients/CantripGatewayMac/windows/) |
| **Cantrip Agent** | iPhone, iPhone Duo, iPad, Apple Watch | Mobile & tablet workspace, Spaces, approvals & Watch voice | [`Clients/CantripIOS/`](Clients/CantripIOS/) |
| **Familiar** | iPhone, iPhone Duo, iPad | Personal companion for daily trackers, suggestions & voice | [`Clients/CantripFamiliar/`](Clients/CantripFamiliar/) |
| **Browser remote** | Any modern browser | Zero-install web client served by your Mac or Windows host | Built into host |

## Guides & helpful commands

- **Start here:** [Full User Guide](docs/README.md) · [Everyday tasks](docs/everyday-tasks.md) · [Keyboard shortcuts](docs/keyboard-shortcuts.md) · [Updates & troubleshooting](docs/updating-and-troubleshooting.md)
- **Go deeper:** [Choose an AI backend](docs/backends.md) · [Live cards](docs/cards.md) · [Connectors, MCP & skills](docs/extensions-and-skills.md) · [Headless & background host](docs/headless.md) · [Multi-device cluster](docs/cluster.md)
- **Everyday CLI commands (`cantrip --help` for the full list):**
  - `cantrip "question"` — ask from Terminal (or pipe text in: `cat error.log | cantrip "what failed?"`)
  - `cantrip doctor` / `cantrip status` — check host health, backends, and remote reachability
  - `cantrip pair` — show a pairing QR code and link in your Terminal (after turning on Remote Control)
  - `cantrip daemon start` / `stop` / `restart` — run Cantrip headlessly in the background

## Contributing & development

| Component | Build & check commands |
|---|---|
| **Mac host** ([`Sources/Cantrip/`](Sources/Cantrip/)) | `make check`, `make build`, `make test`, `Scripts/verify-gate` ([Verification](Verification/README.md)) |
| **Home Window (macOS)** ([`Clients/CantripGatewayMac/`](Clients/CantripGatewayMac/)) | Built into `Cantrip.app` via `make app`; unit tests from its folder: `make test` |
| **Cantrip Agent & Watch** ([`Clients/CantripIOS/`](Clients/CantripIOS/)) | `xcodegen generate`, then `Scripts/cantrip-verify run <feature-id>` |
| **Familiar** ([`Clients/CantripFamiliar/`](Clients/CantripFamiliar/)) | `xcodegen generate`, then `Scripts/cantrip-verify run familiar-suite` |
| **Cantrip for Windows** ([`Clients/CantripGatewayMac/windows/`](Clients/CantripGatewayMac/windows/)) | `npm ci`, `npm run typecheck`, `npm test`, `npm run build` |

See [Plugins](PLUGINS.md), [Backend onboarding](BACKEND-ONBOARDING.md), and [Feature-mapped QA](docs/feature-map.json).
