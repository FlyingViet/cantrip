[User Guide](README.md) / Mac setup

# Install and start on Mac

**You need:** macOS 14 or later, Xcode Command Line Tools, and one working AI
backend. Cantrip itself does not include a cloud subscription or a local model.

## 1. Install the Apple command-line tools

Open **Terminal** and run:

```sh
xcode-select -p
```

If this prints a developer-tools path, continue. If it reports that the tools
are missing, run the following and finish Apple's installer before continuing:

```sh
xcode-select --install
```

## 2. Set up one AI backend

Follow [backend setup](backends.md#install-and-sign-in-to-a-cloud-backend).
For a cloud backend, open its CLI in Terminal and finish signing in.
For a local model, start an OpenAI-compatible server and use
[the local-model instructions](backends.md#connect-a-local-model).

**Expected result:** your chosen backend can answer a simple question outside
Cantrip. You do not need to install all the backends.

## 3. Install Cantrip

### Option A — Homebrew Cask (recommended)

Install the Developer ID-signed, Apple-notarized release DMG and the `cantrip` CLI binary together:

```sh
brew tap FlyingViet/cantrip https://github.com/FlyingViet/cantrip
brew install --cask cantrip
```

The cask (`Casks/cantrip.rb`) uses an immutable versioned GitHub Release DMG URL with a pinned SHA-256 checksum, standard `app` and `binary` stanzas, and no downloaded installer scripts.

To verify Gatekeeper notarization after install:

```sh
spctl --assess --type execute -v /Applications/Cantrip.app
```

### Option B — Download the notarized DMG directly

1. Download **Cantrip-X.Y.Z.dmg** and **Cantrip-X.Y.Z.dmg.sha256** from the
   [latest release](https://github.com/FlyingViet/cantrip/releases/latest).
2. Verify the checksum with `shasum -a 256 -c Cantrip-X.Y.Z.dmg.sha256`.
3. Open the DMG, drag **Cantrip** to **Applications**, and open Cantrip from Applications.
4. For the `cantrip` terminal command, open **Settings** (**Command+,**) › **General** ›
   **Install Command-Line Tool** (or opt in during the Setup Wizard).

This copy updates itself from GitHub releases (see
[Update on Mac](updating-and-troubleshooting.md#a-downloaded-cantrip)).

### Option C — Build from source

Run these commands in Terminal:

```sh
mkdir -p ~/Coding
git clone https://github.com/FlyingViet/cantrip.git ~/Coding/Cantrip
cd ~/Coding/Cantrip
./install.sh
```

If that folder already contains your Cantrip checkout, do not clone over it;
use [the update instructions](updating-and-troubleshooting.md#update-on-mac).

`./install.sh` refuses to run under `root`/`sudo`, builds and signs `Cantrip.app` in the checkout, installs the `~/.local/bin/cantrip` symlink without clobbering unrelated binaries, and only edits your shell rc file if you explicitly pass `--update-rc`. Keep this folder: the app's update and rebuild commands use it.

Before building, `./install.sh` runs the [verification gate](../Verification/README.md), which needs full Xcode (for `swift test`) and Java (for the TLA+ model checker). If either is missing the install stops and says what failed. `CANTRIP_VERIFY_OVERRIDE="why" ./install.sh` builds without the gate and logs the reason in `~/.cache/Cantrip/verify-gate/overrides.log`.

**Expected result:** a Cantrip sparkle icon appears in the macOS menu bar.

## 4. Complete the 60-second First-Run Setup Wizard

On a fresh install, Cantrip opens its **3-step Setup Wizard** automatically (you can click **Finish later** at any step and re-run it anytime from the menu bar › **Run Setup Wizard…** or **Settings › General › Run Setup Wizard…**):

1. **Step 1 — Connect an AI backend:** Cantrip checks your PATH directly for `claude`, `copilot`, `codex`, and `agy` (without running shell startup scripts or uploading telemetry) and probes only fixed loopback endpoints `127.0.0.1:11434` and `127.0.0.1:8000` with strict schema validation, proxies/redirects disabled, and 0.5–2s deadlines. It shows **Ready** or **Needs sign-in** status with one-click setup commands and selects the first ready backend.
2. **Step 2 — Choose a conservative starter preset:**
   - **Personal Assistant** — enables Cantrip Home with Privacy Gate set to **Enforce**. Remote Control, **Act on my behalf**, and all personal-data sources (Memory vault, Spotlight documents, Calendar, Mac location) stay **OFF** unless you individually opt in.
   - **Coding Harness** — enables Agent Policy and offers Seatbelt **Workspace Write** guidance (per tab or per project folder). **Act on my behalf**, all CLI permission bypasses (Claude bypass, Copilot Allow All Tools, Codex full access), personal context, and Remote Control stay **OFF**.
   - **Both** — combines both workflows with zero cumulative permission escalation and separate explicit checkboxes for each personal-data source, the `~/.local/bin/cantrip` CLI symlink, and the Background Engine.
3. **Step 3 — Optional two-stage device pairing:** Remote Control remains **OFF** by default. Click **Skip for now** to start chatting immediately on your Mac, or click **Pair iPhone / Watch** to explicitly confirm enabling the encrypted LAN/Bonjour listener first, then view a **5-minute single-use pairing QR ticket** (never embedding your long-lived bearer token) with a visible **LAN listener active** banner and instant **Revoke** / **Rotate** controls.

You can adjust any setting later across Cantrip's 7 Settings pages (**General**, **Models**, **Workspace & Memory**, **Tools & Integrations**, **Voice & Alerts**, **Devices**, and **Privacy & Safety**). See [permissions and privacy](privacy-and-memory.md) before sharing sensitive data.

## 5. Ask your first question

1. Press **Option+Space** to open Cantrip.
2. Type `Explain what a working directory is in two sentences.`
3. Press **Return**.
4. Wait for the answer to appear in the panel.

If an app suggestion is selected instead, **Command+Return** sends your text
to the AI. While an AI run is already active, that same shortcut interrupts
and redirects it.

**Expected result:** the selected backend's answer streams into Cantrip. If
you see a sign-in or missing-command error, use
[backend troubleshooting](updating-and-troubleshooting.md#the-backend-is-missing-or-not-authenticated).

## 6. Make it available after login

Open **Settings › General** and enable **Open at login**. This starts Cantrip after you
sign in to macOS, not at the FileVault or pre-login screen.

To keep tabs running when you quit or update Cantrip, also turn on **Keep agents running when
Cantrip quits** (macOS 26) under **Settings › General**. Tabs, Cantrip Home and paired devices then run in a background process
that starts at login, and the app becomes its window: ⌥Space opens a panel with the Home window's
chat, and the menu bar opens the Home window. See
[Keep agents running when Cantrip quits](headless.md#keep-agents-running-when-cantrip-quits).

To open it manually later:

```sh
open ~/Coding/Cantrip/Cantrip.app
```

Continue with [everyday tasks](everyday-tasks.md) or
[connect Cantrip Agent](remote-control.md).
