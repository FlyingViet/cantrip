# AGENTS.md — Cantrip Agent (iOS client)

Native SwiftUI iPhone, iPad and Apple Watch client for Cantrip on the Mac: Cantrip Home, every
project tab, voice and chat. This is `Clients/CantripIOS` in the Cantrip monorepo; see
`README.md` for pairing, features and setup. The Xcode project, app scheme and target, test
targets and Swift module keep the app's original internal name, `Hermes`.

## Verification, Linter & Architecture Rules (see `../../AGENTS.md`)
- **Required pre-commit linter:** run `make check` from the repo root before committing. It enforces Swift/Windows mascot parity, Windows `npm run typecheck` on mascot/Windows edits, watchOS TN3135 rules (no `Network`/`NWConnection` in `Watch/`, async `AVAudioSession.activate` before WebSocket), Siri ITMS-90626 Apple-name bans, `asyncAfter`/`Task.sleep` baseline limits, `docs/feature-map.json` validity, domain module boundaries, the 2,200-line Swift file ceiling, `swiftui-stack-safety` (max 14 chained modals / 24 chained modifiers on one SwiftUI expression so Release arm64 builds never blow iOS's 1 MB main-thread stack in `___chkstk_darwin`), and the public-repo privacy scan.
- **Release launch & arm64 stack gate:** before TestFlight upload, `.github/workflows/ios-testflight.yml` runs `../../Scripts/ios-release-launch-check.py --device "iPhone Duo" --audit-archive ...` to verify BOTH a Release (`-O`) Duo simulator launch AND arm64 SwiftUI stack-frame safety (`<= 24` dynamic allocas, `<= 16 KB` static frame, zero `___chkstk_darwin`). On a clean git working tree, `ios-release-launch-check.py` records a 24h SHA-keyed pass stamp (in `$CANTRIP_LAUNCH_CHECK_CACHE_DIR` or `~/.cache/cantrip/launch-check-stamps/`, auto-pruned after 7d; bypass with `--no-cache` or `--force`) so CI skips duplicating a matching local simulator build+boot on the same commit while ALWAYS executing `--audit-archive` on the freshly archived arm64 binary. Keep heavy SwiftUI modal/observer chains split into shallow `ViewModifier` structs (e.g. `Sources/Chat/ChatView+Presentations.swift`) and flatten multi-generic shell views (`DuoShellColumns`).
- **Feature Map & Simulator Pool CLI:** prefer `../../Scripts/cantrip-verify list|show|run <feature-id>` (e.g. `ios-duplex-voice`, `ios-mascot`, `ios-image-viewer`, `duo-top-bar`, `watch-suite`, `watch-mascot-face`) over ad-hoc simulator scripts. It leases/releases simulators through `Cantrip sim acquire`/`release` (never call `simctl create/clone/delete/erase`). Keep `../../docs/feature-map.json` updated when adding or changing user-facing features or navigation paths.
- **Fuzz & TLA+ checks:** changes to full-duplex voice or audio lifecycle (`WatchDuplex*`, `DuplexVoice*`, `DuplexAudioEngine*`) must pass deterministic state-machine fuzz tests (`CantripWatchTests/WatchDuplexFuzzTests`, `HermesTests/DuplexVoiceFuzzTests`; override seed with `CANTRIP_FUZZ_SEED`) and root `make check-formal` (`Specs/tla/DuplexVoiceLifecycle.tla`).
- **Domain module boundaries & size/timer rules:** keep `Sources/Remote/` (`CantripRemoteModels`, `CantripRemoteTransport`, `CantripRemoteAPI*`, `CantripRemoteModel+*`, and `Sources/CantripRemote.swift`) free of `SwiftUI`/`MarkdownUI` (views live in `Sources/Remote/CantripRemoteViews.swift`), and keep `Sources/Chat/ChatViewModel.swift` free of `MarkdownUI`. Split new logic into domain modules rather than growing any Swift file past 2,200 lines. Avoid new `asyncAfter`/`Task.sleep` workarounds; if a bounded protocol timer is genuinely required, annotate the line with `// check:allow-timer: <reason>`.

## Build / run
- `xcodegen generate`, then build or test with
  `GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.bareRepository GIT_CONFIG_VALUE_0=all`
  so SwiftPM can use its scoped bare-repository cache.
- The `.xcodeproj` is generated (git-ignored); regenerate after editing `project.yml`.
- Unit tests: `xcodebuild test -scheme Hermes` on an iOS simulator. The `HermesUITests` scheme
  runs real-touch checks against DEBUG-only fixture screens. The folded Duo simulator ignores
  `XCUIDevice` orientation; launch with `-CantripUITestLandscape` to turn the window instead.
- The iOS app embeds the Apple Watch app; build or test it alone with the `CantripWatch` scheme
  on a watchOS simulator.
- iOS 26+, universal (`TARGETED_DEVICE_FAMILY "1,2"`). Set your own bundle id +
  signing team in `project.yml` before building to a device.
- Use the selected Xcode SDK without raising the iOS 26 deployment target.
  Duo-specific simulation/reserved-region APIs require Xcode/iOS 27.1.
- TestFlight builds come from `.github/workflows/ios-testflight.yml` at the repo root.

## How it connects
- Talks to Cantrip's authenticated REST API under `/api/v1/` on the paired Mac
  (`CantripRemoteAPI` in `Sources/Remote/CantripRemoteAPI.swift` and `CantripRemoteModel` in
  `Sources/CantripRemote.swift`), sending the pairing token as a bearer token. Nothing is
  hardcoded: each user pairs with their own Mac.
- Routes, in order: the saved Tailscale Serve HTTPS URL; the local network, found with Bonjour
  (`_cantrip-remote._tcp`); an optional direct `host:port`. The local-network and direct routes
  run the same HTTP inside TLS 1.2 with a pre-shared key from the pairing token
  (`CantripLANProtocol`). Plain HTTP is accepted only on loopback.
- The Mac owns every tab, queue and run, so closing iOS never stops work. The app polls
  (1.5 s while the visible tab works, 5 s otherwise) and reloads on foreground.
- Before a send or other change, an authenticated read confirms the route and the needed host
  capability; the write then goes once on that route. Writes are never replayed automatically.
- New features are gated by capability flags in session snapshots (`supports…`); an older Mac
  shows an update notice instead of failing.
- `cantrip pair` links (`cantripagent://pair?…`) are parsed by `CantripPairingLink` in
  `Sources/CantripPairing.swift`.

## Voice
- Fully on-device: FluidAudio Parakeet EOU 120M (320 ms model) is the default
  STT engine; `SFSpeechRecognizer` with `requiresOnDeviceRecognition` is the
  fallback. Turn-by-turn replies are spoken by `AVSpeechSynthesizer` (default), Phonon
  (`PhononVoiceEngine`, Neural Engine and CPU, opt-in 135 MB download) or Qwen. When Phonon fails, the
  system voice says the rest. Familiar never offers Phonon (`PhononVoiceEngine.isOffered`).
  Why Phonon: `../../docs/reply-voice-evaluation.md`.
- The AVAudioEngine tap deep-copies buffers into one bounded serial consumer.
  A generation token prevents EOU/timer/cancellation races from submitting an
  utterance twice. Parakeet and Qwen release memory before switching engines.

## Mac-side prerequisite
Cantrip must be running on the Mac with Remote control on. A client feature that needs a new
endpoint or capability flag needs the matching host change in `Sources/Cantrip/`; a change that
spans the host and this app is one commit.

## Conventions
- Keep SwiftUI `body` lean (extract subviews) — the type-checker chokes on long chains.
- `ChatNavigationView` keeps one navigation stack on iPhone (including Duo);
  iPad uses adaptive split navigation, with a sidebar at regular width and a
  drawer when compact. Never switch stack types based on folding or window width.
  Keep drafts, voice, and run ownership outside size-dependent branches.
- `ChatDisplayObserver` reads window-local vertical-bar traits, the hinge (`onHingeChange`) and
  the window's own bounds (never the keyboard-shortened content).
  On a Duo, `ChatHeader` (`usesDuoBar`) leaves its actions to the Duo bar below, in the native
  vertical toolbar wherever the system has one. On an unfolded iPhone Duo (vertical bar + hinge not
  closed, either orientation: `ChatDisplayTraits.isUnfoldedDuo`) the bar leads with a sidebar
  toggle instead of Tabs. The toggle shows `CantripDuoSidebar` beside the same
  stack; its open state is saved (`cantrip.duoSidebar.open`), so folding, rotation and the keyboard
  never change it. When the window can't keep the chat 400 pt wide beside it (split screen, or
  unfolded upright) the sidebar slides over the dimmed chat instead (`ChatNavigationView.overlaysSidebar`),
  with its own unsaved open state that starts closed; a tap outside, the toggle or a pick closes it.
  Folded, the Tabs button toggles the tab drawer (the vertical bar stays tappable above it). On a
  Duo, in every pose and with the sidebar open or closed, the side controls are one bar
  (`CantripDuoBarItems`, Sources/CantripDuoBar.swift), always open (no pill or minimizing, since
  2026-11-18), holding only actions: Tabs (folded) or the sidebar toggle (unfolded), Settings, View Mac
  and the menu. The left menu is one view everywhere, `CantripDuoSidebar` (the Mac Home window's design:
  Pip header with search, Home's sections as rows, Background jobs, sectioned tabs, skills, the
  connection): `placement: .beside` next to (or over) the chat on the unfolded Duo (ids
  `duo.sidebar.*`), `.drawer` as the tab drawer's panel on iPhone, the folded Duo and the unfolded Duo
  with the sidebar put away, and as iPad's sidebar column (ids `drawer.*`). A section or tab row closes
  the drawer and opens it, from a tab too; the footer has Settings only where there's no Duo bar
  (`ChatDisplayTraits.hasDuoBar`). Home's sections are never on the bar or, on a Duo, a bottom bar. Where the system has a vertical bar
  (folded, unfolded on its side) the bar is one `.bottomBar` group with
  `.axisBehavior(.verticalPreferred)` (`CantripDuoVerticalBar`); re-id the host by
  `CantripDuoBarLayout` (posture, Home or tab, View Mac). Settings, View Mac and the menu are
  `.visibilityPriority(.low)`, so a short bar (folded landscape, a Live Activity) moves them into the
  system's "…" before Tabs. Upright, the app draws the actions at the bottom of its
  rail (`CantripDuoAppRail`, within thumb reach, text capped at xxxLarge). Home's
  `TabView` tab bar is always hidden; other iPhones use `CantripHomeCompactTabBar`. A project tab on the Duo
  (folded or not) has no "‹ Home": the left-edge swipe and the Tabs button (folded; unfolded, the
  sidebar toggle) bring out the tab picker, with Home and its sections pinned first (`usesDuoTabPicker`). Other
  iPhones keep "‹ Home" and the swipe back to Home. Do not infer Duo from dimensions or device
  names. `AGENTGATEWAY_DUO_SDK` is selected by SDK in `project.yml`, not by the
  Swift compiler version; keep both SDK and iOS availability guards.
- Paired Macs live in `ServerProfiles`; each pairing token is stored separately in Keychain
  (this device only). Settings uses blank pairing drafts, never live bindings to active
  credentials.
- Settings is one map on every client (`Sources/Settings`, compiled by the Mac's Home window too): a status
  card, then `SettingsPage` (Macs, Models, Tools & sign-ins, Home & tabs, Memory, Voice,
  Location, Notifications, Appearance, About & Updates). Pages are written once; sheets that double as pages take
  `embedded: true` (`CantripSheetStack`). Stack on iPhone, side by side on an unfolded Duo and the
  Mac; the only new key is `cantrip.settings.lastPage`. Keep existing `@AppStorage` keys: settings
  saved by the previous version must keep their values (`SettingsMapTests`). Each page shows its
  scope (`SettingsScopeLabel`).
- The chat menu holds only the open tab's actions (`CantripTabActions` sections); app-wide items
  belong in Settings or the Tabs drawer (its footer has the Settings gear).
- The alert `installationID` is bound to the device by a this-device-only Keychain
  marker. A transferred/restored install gets a fresh ID (its alerts become pending
  until re-paired). Removing a server whose token is missing clears only local
  alert state; it never unregisters on the Mac.
- Code for the retired gateway integration (`HermesClient`, the `copilot`/`local` lanes,
  `ServerSettingsSections`) only appears on installs that saved a gateway before it was retired;
  don't build on it.
- The macOS Home window (`../CantripGatewayMac`, embedded in `Cantrip.app` as `CantripHomeWindow.bundle`)
  and Familiar (`../CantripFamiliar`) both compile `Sources/` and `Shared/`, so Home logic stays
  identical across macOS, iOS/Duo, and Familiar.
  Keep UIKit, ActivityKit and AVAudioSession use behind `#if os(iOS)` (imports
  behind `#if canImport(UIKit)`); `../CantripGatewayMac` supplies AppKit equivalents in its
  `Sources/Platform`.
  After changing shared code, run `make test` in `../CantripGatewayMac` and `make check` at the repo root before pushing.
- The Apple Watch app (`CantripWatch` target, `Watch/`, tests in `WatchTests/`) is kept out of
  `Sources/` and `Shared/` so the Mac target never compiles it. It records m4a (AAC mono 16 kHz) for
  the Mac to transcribe (watchOS has no Speech framework), speaks replies with
  `AVSpeechSynthesizer`, and signs every request with its own P-256 key (Secure Enclave; software
  only in the simulator) per the `cantrip-device-v1` scheme in `CantripWatchProtocol.swift`. Routes:
  the iPhone's Tailscale URL, then the Mac's optional internet URL. Setup goes through
  `Sources/CantripWatchLink.swift` (iOS only, `#if os(iOS) && canImport(WatchConnectivity)`), which
  registers the watch's public key with the selected Mac using the pairing token. DEBUG builds read
  `CANTRIP_WATCH_QA` (base64 JSON, see `WatchQA.swift`) to run in the simulator without an iPhone.
  watchOS `URLSession` ignores custom `URLProtocol`s, so client tests inject a transport.
- Never animate `Text` size per frame (Canvas/TimelineView): every new size is a fresh
  glyph rasterization that macOS keeps, so memory grows without bound. Animate shapes, or
  fill a glyph outline (`CantripMascotRenderer.GlyphOutline`) at the frame's size.
