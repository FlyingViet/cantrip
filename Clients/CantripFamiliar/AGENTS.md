# AGENTS.md — Familiar (`Clients/CantripFamiliar`)

Native SwiftUI iPhone and iPhone Duo personal companion (Suggestions you approve, a life Dashboard, and a Companion with chat and full-duplex Voice). Compiles shared pairing, networking, rich-card, mascot, and duplex voice code directly from `../CantripIOS/Sources/` and `../CantripIOS/Shared/`. See `README.md`, `../../docs/spaces-and-familiar.md`, and `../../AGENTS.md` (source of truth for monorepo rules).

## Verification, Linter & Architecture Rules (see `../../AGENTS.md`)
- **Required pre-commit linter:** run `make check` from the repo root before committing. It enforces Swift/Windows mascot parity, Windows `npm run typecheck` on mascot/Windows edits, Siri ITMS-90626 Apple-name bans, `asyncAfter`/`Task.sleep` baseline limits, `docs/feature-map.json` validation, domain module boundaries, the 2,200-line Swift file ceiling, and the public-repo privacy scan.
- **Feature Map & Simulator Pool CLI:** verify changes via `../../Scripts/cantrip-verify run familiar-suite`, `familiar-duo-layout` and `familiar-sections-ui` (leases/releases simulators through `Cantrip sim acquire`/`release`; never call `simctl create/clone/delete/erase`). Update `../../docs/feature-map.json` whenever adding or changing user-facing features or navigation paths.
- **Shared code & duplex voice checks:** never fork shared logic from `../CantripIOS/Sources/`. When editing shared `../CantripIOS/Sources/` files, also run `make test` in `../CantripGatewayMac` and affected `../../Scripts/cantrip-verify` iOS/Watch targets. Changes to duplex voice must also pass `HermesTests/DuplexVoiceFuzzTests` and root `make check-formal` (`Specs/tla/DuplexVoiceLifecycle.tla`).
- **Domain module boundaries & size/timer rules:** respect the UI-free boundaries on `../CantripIOS/Sources/Remote/` and `Chat/ChatViewModel.swift`, keep Swift files under 2,200 lines, and avoid new `asyncAfter`/`Task.sleep` workarounds (annotate genuinely required bounded timers with `// check:allow-timer: <reason>`).

## Build / run
- `xcodegen generate` after editing `project.yml` or adding/moving files (`.xcodeproj` is git-ignored).
- Unit tests & UI fixtures: `../../Scripts/cantrip-verify run familiar-suite` or `familiar-duo-layout`; DEBUG launch flag `-FamiliarUITestSection suggestions|dashboard|companion` opens a section directly on a leased simulator; `FamiliarSectionsUITests` drives a paired loopback host when `TEST_RUNNER_FAMILIAR_QA_URL`/`_TOKEN` are set.
- Nothing a suggestion proposes runs before the user approves it; keep Approve on the host's accept route.
- Keep Familiar notifications and sessions strictly isolated from Cantrip Agent (`RemotePushTopic.familiar`, dedicated `ChatSession.familiarID`).
