# Familiar (`CantripFamiliar`)

A focused iPhone and iPhone Duo personal-agent companion for your paired Cantrip Mac.

- **Chat (first tab):** A calm 1:1 personal conversation with Familiar featuring measured bottom-anchored transcript scrolling (staying cleanly anchored to the latest message across launch, tab switches, streaming, keyboard dismiss, and Duo posture changes, with automatic upward history paging and a **Latest** jump pill when scrolled up), live previews (live Agent Chrome browser preview with full-screen zoom viewer, live streaming reasoning steps, folded progress notes, pinned subagents, inline MCP Apps, inline Mac image previews, rich cards, and Space launch cards), clickable Markdown and bare-URL hyperlinks across replies and prompts, inline Bitwarden/policy approvals, and full queued-message support (queue follow-ups while streaming, delivery override picker, Send now, Remove, Stop-to-pause and Resume, and interactive question replies).
- **Today (For You):** Proactive suggestions from Cantrip Home's Proactive Scout and scheduled tasks, with clickable links, one-tap actions, snooze, dismiss cooldowns, and topic muting—plus pinned Spaces and live-preview native Cantrip View thumbnails.
- **Spaces:** Interactive mini-apps built by your agent via `cantrip-space` blocks and launched directly inside an offline sandboxed `WKWebView` with Cantrip's bundled iOS & iPhone Duo UI kit, automatic Duo viewport scaling and fold-crease awareness (`cantrip.viewport`, `.duo-split`, `.stage`), clickable external `http(s)`/`mailto:`/`tel:` hyperlinks opening outside the sandbox, Mac-synced persistent state (`cantrip.state`), verified read-only data bindings (`cantrip.data`), confirmation-gated actions (`cantrip.action`), live hot-reload without rebuilding the app, and an adaptive grid of live-preview native Cantrip View thumbnails.
- **Push notifications (OTA):** Opt-in APNs alerts in **Familiar Settings → Notifications** for finished Familiar replies, Bitwarden/policy approval prompts, and high-urgency Scout suggestions (`apns-topic: com.itzhoang.cantrip.familiar`), with independent app badges and strict isolation from Cantrip Agent. Approvals, private replies, and private suggestions send generic redacted APNs payloads; runtime registration reads `embedded.mobileprovision`'s `aps-environment` (falling back to `CantripPushEnvironment`).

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
