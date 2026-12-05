# Familiar (`CantripFamiliar`)

A focused iPhone and iPhone Duo personal-agent companion for your paired Cantrip Mac.

- **Chat (first tab):** A calm 1:1 personal conversation with Cantrip Home featuring inline Space launch cards and rich cards.
- **Today (For You):** Proactive suggestions from Cantrip Home's Proactive Scout and scheduled tasks, with one-tap actions, snooze, dismiss cooldowns, and topic muting—plus pinned Spaces and native Cantrip Views.
- **Spaces:** Interactive mini-apps built by your agent via `cantrip-space` blocks and launched directly inside an offline sandboxed `WKWebView` with Cantrip's bundled iOS & iPhone Duo UI kit, automatic Duo viewport scaling and fold-crease awareness (`cantrip.viewport`, `.duo-split`, `.stage`), Mac-synced persistent state (`cantrip.state`), verified read-only data bindings (`cantrip.data`), confirmation-gated actions (`cantrip.action`), and live hot-reload without rebuilding the app.

## iPhone Duo Support

Familiar adapts natively across every iPhone Duo posture (iOS 27.1/27.2 SDK):
- **Folded:** Native vertical action bar (navigation drawer toggle, New Space, Proactive Scout, Settings) with a swipe-from-anywhere left drawer and no bottom tab bar.
- **Unfolded landscape:** Native vertical action bar + toggleable persistent left sidebar beside the active tab, and full-width Spaces.
- **Unfolded upright:** App-drawn right-edge action rail + overlay left sidebar (starts closed to keep full content width).
- **Book & Tabletop:** Spaces receive live hinge division crease geometry via `cantrip.viewport` and `.duo-split`, plus automatic overflow protection and locked WebKit text sizing across fold transitions.

## Building

Familiar shares pairing, networking, Keychain, card rendering, and voice sources with `../CantripIOS/Sources`:

```sh
cd Clients/CantripFamiliar
xcodegen generate
open CantripFamiliar.xcodeproj
```

See [../../docs/spaces-and-familiar.md](../../docs/spaces-and-familiar.md) for the host APIs, Space bridge reference, and Proactive Scout configuration.
