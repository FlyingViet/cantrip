# Familiar (`CantripFamiliar`)

A focused iPhone and iPhone Duo personal-agent companion for your paired Cantrip Mac.

- **Today (For You):** Proactive suggestions from Cantrip Home's Proactive Scout and scheduled tasks, with one-tap actions, snooze, dismiss cooldowns, and topic muting—plus pinned Spaces and native Cantrip Views.
- **Spaces:** Interactive mini-apps built by your agent via `cantrip-space` blocks and launched directly inside an offline sandboxed `WKWebView` with Cantrip's bundled iOS UI kit, Mac-synced persistent state (`cantrip.state`), verified read-only data bindings (`cantrip.data`), confirmation-gated actions (`cantrip.action`), and live hot-reload without rebuilding the app.
- **Chat:** A calm 1:1 personal conversation with Cantrip Home featuring inline Space launch cards and rich cards.

## Building

Familiar shares pairing, networking, Keychain, card rendering, and voice sources with `../CantripIOS/Sources`:

```sh
cd Clients/CantripFamiliar
xcodegen generate
open CantripFamiliar.xcodeproj
```

See [../../docs/spaces-and-familiar.md](../../docs/spaces-and-familiar.md) for the host APIs, Space bridge reference, and Proactive Scout configuration.
