# Cantrip Monorepo

## Platforms

- macOS reference app: Swift sources in `Sources/Cantrip/`
- Windows app: Electron + TypeScript in `windows/`
- Cantrip Agent (iPhone/iPad/Watch; Xcode project, scheme and module `Hermes`): `Clients/CantripIOS/`
- Cantrip Gateway Mac (compiles `Clients/CantripIOS` for macOS; also builds the host's Home window
  plug-in): `Clients/CantripGatewayMac/`; Cantrip Gateway for Windows: `Clients/CantripGatewayMac/windows/`
- Each client keeps its own build system and AGENTS.md; read the client's AGENTS.md before editing it.
  A change that spans clients is one commit.
- Shared plugin example: `Examples/plugins/hello-dashboard/`

## macOS commands

- `make check` — fast linter & cross-platform parity check (Swift/Windows mascot moods, styles, outfits & wire contracts, Windows `npm run typecheck` when Windows/mascot files change, watchOS TN3135 `NWConnection` & async audio activation guards, Siri ITMS-90626 Apple-name check, `asyncAfter`/`Task.sleep` baseline guard, `docs/feature-map.json` validation, domain module-boundary & 2,200-line file-size guards, and privacy scan hook)
- `make check-formal` — runs TLC (`tla2tools.jar`, cached in `~/.cache/Cantrip/tools/`) over `Specs/tla/DuplexVoiceLifecycle.tla` and `Specs/tla/ChildTabMergeRollout.tla` and exports TLC-verified Mermaid statecharts under `Specs/tla/charts/`.
- `Scripts/cantrip-verify` — shared Feature Map (`docs/feature-map.json`) verification driver across macOS host, iOS/Duo, Familiar, and Watch. Run `Scripts/cantrip-verify list`, `Scripts/cantrip-verify show <feature-id>`, or `Scripts/cantrip-verify run <feature-id>` (automatically leases/releases simulators through `Cantrip sim acquire`/`release` and writes JSON reports + verified PNG screenshots; never invent one-off `simctl` harnesses).
- Deterministic state-machine fuzz tests with delta-debugging shrinking (override seed via `CANTRIP_FUZZ_SEED`): `swift test --filter ChildTabMergeFuzzXCTests`, `CantripWatchTests/WatchDuplexFuzzTests`, and `HermesTests/DuplexVoiceFuzzTests`.
- `make build`
- `make test`
- `./install.sh`

## Domain Module Layout

Large hub files are split into cohesive domain directories with boundaries enforced by `make check`:
- Host control plane: `Sources/Cantrip/RemoteControlServer.swift` + `Sources/Cantrip/RemoteControl/` (UI-free)
- Host session engine: `Sources/Cantrip/ChatSession.swift` + `Sources/Cantrip/Session/` (UI-free)
- Host macOS panel UI: `Sources/Cantrip/LauncherView.swift` + `Sources/Cantrip/Launcher/`
- Client Remote stack: `Clients/CantripIOS/Sources/CantripRemote.swift` + `Clients/CantripIOS/Sources/Remote/` (Models/Transport/API/Model stay SwiftUI/MarkdownUI-free; views live in `Remote/CantripRemoteViews.swift`)
- Client Chat stack: `Clients/CantripIOS/Sources/ChatView.swift` + `Clients/CantripIOS/Sources/Chat/` (`ChatViewModel` stays MarkdownUI-free)

Requires macOS 14+ and Xcode Command Line Tools.

## Windows commands

Run from `windows/`:

- `npm ci`
- `npm test`
- `npm run typecheck`
- `npm run build`
- `npm run package:win`

Requires Windows 10/11 and Node.js 20.19+.

## Client commands

- Cantrip Gateway Mac, from `Clients/CantripGatewayMac/`: `make test`, `make build`, `make install`
- Cantrip Agent, from `Clients/CantripIOS/`: `xcodegen generate`, then `xcodebuild test -scheme Hermes`
  on a simulator. Shared code changes also need Gateway Mac's `make test`.
- Cantrip Gateway for Windows, from `Clients/CantripGatewayMac/windows/`: `npm ci`, `npm run typecheck`,
  `npm test`, `npm run build`

Release tags: `vX.Y` / `vX.Y.Z` host, `windows-vX.Y.Z` Cantrip for Windows, `gateway-mac-vX.Y.Z`
Gateway Mac (its release also carries the Gateway Windows installer). iOS ships through
`ios-testflight.yml`.

## Conventions

- Keep platform-specific OS integrations in their platform directory.
- Keep the plugin manifest schema compatible across platforms.
- Never weaken renderer/plugin sandboxing or expose Node APIs to web content.
- Validate all privileged IPC in the platform host process.
- Update the relevant platform README and `windows/PARITY.md` when behavior changes.
- Before adding an AI backend or changing how one integrates, read and follow
  `BACKEND-ONBOARDING.md`, and keep its known-gaps table current.
