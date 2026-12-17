# Familiar (`CantripFamiliar`)

A focused iPhone and iPhone Duo personal-agent companion for your paired Cantrip Mac.

Familiar opens directly into the conversation. Tap the waveform to talk, or type to
turn it into Send. Tap the leading menu or swipe right to open Today, Team, Spaces,
Connect, specialists, pinned Spaces and Settings. Back returns to the current
conversation without discarding a draft. More also offers voice, Space creation,
Settings and contextual actions. Appearance follows the system unless overridden.

Chat smooths live reply bursts without delaying the first text or final message.
Reduce Motion and VoiceOver disable streaming animation.

## Personal bots

Enable Home on the paired Mac. Tap the conversation title → **New bot** to set a
name, focus, companion and instructions. The same menu returns to another bot or
Familiar. The last selection is saved per paired Mac; drafts are separate and
stay in memory. Existing specialist profiles retain their previous permissions.

Use **More → Bot settings** for the bot's editable notes, daily/weekday routines,
low-disk watches, connected accounts, collaborators, Pages and skills. The Files
section appears when the bot has saved text output. Only the brief you write is
handed off. Inviting someone to a Team room does not share your direct messages.
Bot voice uses on-device transcription and the selected thread, not the shared
duplex assistant.

Each bot starts without app access. Authorize an account for that bot in
**Connections & Vault → Authorize an app**, then choose Read-only or Ask first.
Signed-in accounts stay behind the Mac's connector broker. Do not paste secrets
or payment details into chat, notes or skills. This is a single-owner pairing,
not separate identities for users who share the pairing credential.

See [bot behavior and verification](../../docs/spaces-and-familiar.md#personal-bots)
for host requirements, limits and the isolated simulator workflow.

## Conversation and navigation

- **Chat:** Scroll up for earlier messages or tap **Latest** to return. The reply arrow quotes a response. Live previews, progress notes, subagents, MCP apps, inline images, widgets, canvases, links, Space launch cards, approvals and questions appear in context. Delivery options and queue controls appear as needed while Familiar works.
- **Today (For You):** Proactive suggestions from Cantrip Home's Proactive Scout and scheduled tasks, with clickable links, one-tap actions, snooze, dismiss cooldowns, and topic muting—plus pinned Spaces and live-preview native Cantrip View thumbnails.
- **Spaces:** Interactive mini-apps built by your agent via `cantrip-space` blocks and launched directly inside an offline sandboxed `WKWebView` with Cantrip's bundled iOS & iPhone Duo UI kit, automatic Duo viewport scaling and fold-crease awareness (`cantrip.viewport`, `.duo-split`, `.stage`), clickable external `http(s)`/`mailto:`/`tel:` hyperlinks opening outside the sandbox, Mac-synced persistent state (`cantrip.state`), verified read-only data bindings (`cantrip.data`), confirmation-gated actions (`cantrip.action`), live hot-reload without rebuilding the app, and an adaptive grid of live-preview native Cantrip View thumbnails.
- **Push notifications (OTA):** Opt-in APNs alerts in **Familiar Settings → Notifications** for finished Familiar replies, Bitwarden/policy approval prompts, and high-urgency Scout suggestions (`apns-topic: com.itzhoang.cantrip.familiar`), with independent app badges and strict isolation from Cantrip Agent. Approvals, private replies, and private suggestions send generic redacted APNs payloads; runtime registration reads `embedded.mobileprovision`'s `aps-environment` (falling back to `CantripPushEnvironment`).

## iPhone Duo Support

Familiar uses the same compact header in every Duo posture. Time and battery fit in the camera-safe band, reclaiming the system side column without a second navigation bar.
- **Folded:** The menu slides over the conversation.
- **Unfolded:** The sidebar can sit beside the conversation. Wide windows support an optional 60/40 Space, canvas or shared context pane. A vertical book crease separates the two panes when active, and navigation overlays a split workspace instead of squeezing the composer.
- **Spaces, Book & Tabletop:** Launching a Space opens full-width with left-aligned time & battery clear of the camera, top-left `< Back`, and top-right Space actions (`Edit`, `Refresh`, `…`). Spaces receive live hinge division crease geometry via `cantrip.viewport` and `.duo-split`, plus automatic overflow protection and locked WebKit text sizing across fold transitions.

## Building

Familiar shares pairing, networking, Keychain, card rendering, and voice sources with `../CantripIOS/Sources`:

```sh
cd Clients/CantripFamiliar
xcodegen generate
open CantripFamiliar.xcodeproj
```

See [../../docs/spaces-and-familiar.md](../../docs/spaces-and-familiar.md) for the host APIs, Space bridge reference, and Proactive Scout configuration.
