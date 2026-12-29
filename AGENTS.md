# Cantrip Monorepo

## Platforms

- macOS reference app: Swift sources in `Sources/Cantrip/` (embeds `CantripHomeWindow.bundle` for both local and remote Mac connections)
- Windows app: Electron + TypeScript in `Clients/CantripGatewayMac/windows/` (the legacy `windows/` was retired)
- Cantrip Agent (iPhone/iPad/Watch; Xcode project, scheme and module `Hermes`): `Clients/CantripIOS/`
- Familiar (iPhone & iPhone Duo personal-agent app, sharing `Clients/CantripIOS/Sources/`): `Clients/CantripFamiliar/`
- Cantrip Home Window for macOS (compiles `Clients/CantripIOS` for macOS into `CantripHomeWindow.bundle` embedded in `Cantrip.app`; standalone `Cantrip Gateway Mac.app` is decommissioned): `Clients/CantripGatewayMac/`
- Cantrip Gateway for Windows (Electron + Preact remote client): `Clients/CantripGatewayMac/windows/`
- Each client keeps its own build system and `AGENTS.md`; read the client's `AGENTS.md` (and this root `AGENTS.md`) before editing it. A change that spans clients is one commit.
- Shared plugin example: `Examples/plugins/hello-dashboard/`

## macOS commands

- `make check` — fast linter & cross-platform parity check (Swift/Windows mascot moods, styles, outfits & wire contracts, Windows `npm run typecheck` when Windows/mascot files change, watchOS TN3135 `NWConnection` & async audio activation guards, Siri ITMS-90626 Apple-name check, `asyncAfter`/`Task.sleep` baseline guard, `docs/feature-map.json` validation, domain module-boundary & 2,200-line file-size guards, `swiftui-stack-safety` iOS 1 MB Release stack guard, `macos-fullsize-window-init` titlebar z-order guard, `voice-mic-startup-auth` preflight/startup mic-prompt guard, `swift-self-shadow` guard for code GitHub's older Swift compiler rejects, `backend-contract` replay of every agent backend's recorded wire through its real adapter (a pass is kept until its files change; alone: `make test-backend-contract`), `retired-mac-app` guard against text that offers the retired standalone Mac client, `temp-home` guard against temporary homes that stay behind, and privacy scan hook)
- `make check-formal` — runs TLC (`tla2tools.jar`, cached in `~/.cache/Cantrip/tools/`) over `Specs/tla/DuplexVoiceLifecycle.tla` and `Specs/tla/ChildTabMergeRollout.tla` and exports TLC-verified Mermaid statecharts under `Specs/tla/charts/`.
- `Scripts/verify-gate` (`make verify-gate`) — the cumulative, fail-closed verification gate ([`Verification/README.md`](Verification/README.md)). Runs every obligation in `Verification/ledger/` (TLC over `Specs/tla/`, real-code trace conformance, differential tests, replay fixtures, source contracts, plus `make check` and the seeded host fuzz suite) and stamps a pass to a SHA-256 fingerprint of the sources. `--ledger` prints each bug with its obligations and `unresolved_failures`; `--full` adds the simulator fuzz suites and `make test`; `make test-verify-gate` runs the gate's own tests.
- `Scripts/cantrip-verify` — shared Feature Map (`docs/feature-map.json`) verification driver across macOS host, iOS/Duo, Familiar, and Watch. Run `Scripts/cantrip-verify list`, `Scripts/cantrip-verify show <feature-id>`, or `Scripts/cantrip-verify run <feature-id>` (automatically leases/releases simulators through `Cantrip sim acquire`/`release` and writes JSON reports + verified PNG screenshots; never invent one-off `simctl` harnesses).
- Deterministic state-machine fuzz tests with delta-debugging shrinking (override seed via `CANTRIP_FUZZ_SEED`): `swift test --filter ChildTabMergeFuzzXCTests`, `CantripWatchTests/WatchDuplexFuzzTests`, and `HermesTests/DuplexVoiceFuzzTests`.
- `Scripts/with-temp-home CMD` — runs a command with a temporary `HOME` and removes it on every way out, also after a kill. Run Swift tests by hand as `Scripts/with-temp-home swift test -j 4 --filter X`, never `HOME=$(mktemp -d) swift test`; a make recipe that needs a home goes in `WITH_TEST_HOME` and uses `$$TEST_HOME`. `make check` (`temp-home`) refuses the old forms.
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

Run from `Clients/CantripGatewayMac/windows/`:

- `npm ci`
- `npm test`
- `npm run typecheck`
- `npm run build`
- `npm run package:win`

Requires Windows 10/11 and Node.js 20.19+.

## Client commands

- Cantrip Home Window (macOS), from `Clients/CantripGatewayMac/`: `make test` (shared macOS/Hermes unit suite). Build the embedded Home window bundle from the repo root with `make home-window` or `make app`.
- Cantrip Agent (iOS/iPad/Watch), from `Clients/CantripIOS/`: `xcodegen generate`, then run `../../Scripts/cantrip-verify run <feature-id>` (or `xcodebuild test -scheme Hermes` on a leased simulator). Shared code changes also need `Clients/CantripGatewayMac`'s `make test`.
- Familiar (iOS/Duo), from `Clients/CantripFamiliar/`: `xcodegen generate`, then verify with `../../Scripts/cantrip-verify run familiar-suite` (and `familiar-duo-layout`, `familiar-sections-ui`).
- Cantrip Gateway for Windows, from `Clients/CantripGatewayMac/windows/`: `npm ci`, `npm run typecheck`,
  `npm test`, `npm run build`

Release tags: `vX.Y` / `vX.Y.Z` macOS host (embeds `CantripHomeWindow.bundle`), `windows-vX.Y.Z` Cantrip for Windows, `gateway-windows-vX.Y.Z` Cantrip Gateway for Windows installer (standalone `gateway-mac-v*` macOS DMGs are retired). iOS ships through `ios-testflight.yml`.

## Mandatory verification gate

- **Every bug fix and every behaviour change adds or extends an obligation** in `Verification/ledger/`, at the strongest tier that fits (MODEL CHECKED, TRACE CONFORMANCE, DIFFERENTIAL, REPLAY FIXTURE, SOURCE CONTRACT), **with a negative control** you have seen fail against the bug or a deliberately broken implementation. A SOURCE CONTRACT alone is never enough for a fixed bug. How: `Verification/README.md`. Every entry of the verification lists is its own file, so two branches that each add one merge by themselves; an entry both changed is a conflict: take one side (`git checkout --ours` or `--theirs` on the file), add what the other changed and `git add` it.
- **A client change needs its suites' results before the gate passes**: `Scripts/verify-gate --record-client missing` runs only the suites whose sources changed; commit `Verification/client-results.jsonl` with the change. A missing, stale or failed result fails the gate.
- A fix that is not proven by real code, not installed, or not made yet goes under `unresolved_failures` with its evidence. Say "pending install" when the host or a client build does not have it yet. Never claim whole-app correctness from a pass.
- Never delete or weaken an obligation, a negative control, a guard or a test to get a pass. Replace it with a stronger one and record the old id under `retired` with the reason.
- `make app`, `./install.sh`, `Scripts/self-update.sh` and `cantrip restart` fail closed without a passing stamp for the exact sources (and, for a restart, for the staged binary). Run `Scripts/verify-gate` before building to install. The only bypass is the logged override (`CANTRIP_VERIFY_OVERRIDE="why"`, `cantrip restart --unverified "why"`); use it only when the user asks for it, and report that you did.
- **No test asserts how long something took or that an animation runs**: it fails on a busy or different machine. Test the order, the thread or the result, call a timer's action directly, and pin the time zone. The cluster's promised limits (a takeover, a move) are the exception, and so are limits that only end a hung test. Don't add UI smoothness tests or a smoothness gate back (frame, hitch, stall or flicker measurements; removed on 2026-12-29 by the owner's decision): check what the UI does with an ordinary test that waits on state.
- Fixtures and traces are sanitized: no real names, emails, phone numbers, tokens, paths or message content.

## Conventions

- Run `make check` at the repo root before committing any host or client change.
- Use `Scripts/cantrip-verify` for simulator/host verification and keep `docs/feature-map.json` updated when adding or changing user-facing features.
- Keep platform-specific OS integrations in their platform directory.
- Keep the plugin manifest schema compatible across platforms.
- Never weaken renderer/plugin sandboxing or expose Node APIs to web content.
- Validate all privileged IPC in the platform host process.
- Update the relevant platform README and `docs/windows.md` (which replaced `windows/PARITY.md`) when behavior changes.
- Before adding an AI backend or changing how one integrates, read and follow
  `BACKEND-ONBOARDING.md`, and keep its known-gaps table current.
