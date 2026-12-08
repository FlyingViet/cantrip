# AGENTS.md — Cantrip Home Window (macOS) & Gateway for Windows

Native macOS Home window plug-in (`CantripHomeWindow.bundle` embedded inside `Cantrip.app`,
handling both local and remote Mac connections; standalone `Cantrip Gateway Mac.app` is
decommissioned) plus Cantrip Gateway for Windows in `windows/`. See `README.md` for architecture
and `../../AGENTS.md` for monorepo-wide rules.

## Verification, Linter & Architecture Rules (see `../../AGENTS.md`)
- **Required pre-commit linter:** run `make check` from the repo root before committing. It enforces Swift/Windows mascot parity, Windows `npm run typecheck` when mascot/Windows files change, `docs/feature-map.json` validation, domain module boundaries, the 2,200-line Swift file ceiling, `asyncAfter`/`Task.sleep` baseline limits, `swiftui-stack-safety`, `macos-fullsize-window-init` (construct `NSWindow(contentRect:styleMask:...)` with `.fullSizeContentView` up front before attaching `contentViewController` so `NSTitlebarContainerView` stays above `contentView`), `voice-mic-startup-auth` (preflight-first mic/speech auth through `VoiceAuthorizationClient`, never on startup/appear or in QA/test mode), and the public-repo privacy scan.
- **Feature Map & Verification CLI:** verify this package via `../../Scripts/cantrip-verify run macos-gateway-home` (runs `make test` here) and run affected iOS/Familiar/Watch features via `../../Scripts/cantrip-verify run <feature-id>` whenever shared `../CantripIOS/Sources/` files change. Keep `../../docs/feature-map.json` updated for user-facing changes.
- **Domain module boundaries & size/timer rules:** keep `../CantripIOS/Sources/Remote/` models/transport/API/state free of `SwiftUI`/`MarkdownUI` (views live in `Remote/CantripRemoteViews.swift`) and `Chat/ChatViewModel.swift` free of `MarkdownUI`. Keep Swift files under 2,200 lines and avoid new `asyncAfter`/`Task.sleep` workarounds (annotate genuinely required bounded timers with `// check:allow-timer: <reason>`).
- **Windows Gateway (`windows/`):** changes touching wire contracts, mascot parity, or Gateway Windows UI must also pass `npm --prefix windows run typecheck` and `npm --prefix windows test -- --run`.

## Build / test
- `make project` (`xcodegen generate`; the `.xcodeproj` is git-ignored) and `make test` (runs macOS + shared `Hermes` unit tests).
- To build the embedded Home window bundle for `Cantrip.app`, run `make home-window` or `make app` from the repo root (do not ship the decommissioned standalone `Cantrip Gateway Mac.app`).
- QA against a real host server without the real pairing token: launch the Debug target
  with `-CantripUITestRemoteURL http://127.0.0.1:<port> -CantripUITestRemoteToken <token>
  -CantripUITestLane home` (same fixture hook as the iOS UI tests).
- Keep Debug builds signed (`make build`/`make test`). An unsigned build's saved
  fixture credential makes the signed test host hit a modal keychain prompt and
  the test runner hangs.

## Rules
- Home logic lives in the iOS app at `../CantripIOS` (module `Hermes`), which project.yml
  compiles directly. Never fork it here: fix shared behavior there, in the same commit as the
  Mac change, and run `make test` here and the iOS tests before pushing.
- This repo holds only Mac UI and platform stand-ins (`Sources/Platform`). Prefer
  an AppKit stand-in here over editing shared code; when shared code must change,
  use `#if os(iOS)` guards that leave iOS behavior identical.
- The app's module name is `Hermes` so shared tests compile unchanged; add only
  suites that don't render UIKit views to the test target in `project.yml`.
- Project tabs open in place, like iOS Home's drawer: `MacHomeNavigation.openTab(_:)` (sidebar,
  handoff cards, Background's `openTab`) sets the shared `.cantrip` lane and `MacHomeWindow`
  switches the `ChatViewModel` on `env.executionLane`. Never force the lane in a view `init`
  (SwiftUI re-runs it whenever `env` changes, which closed every tab). Hidden runs stay
  unopenable on the Mac (`openSession`/`openLog` nil).
- Keep SwiftUI `body` lean and match Cantrip's dark look (WCAG AA contrast).
- Memory: never animate `Text` size per frame (sleeping Pip's "z" grew the app ~17 MB/min
  from cached glyph bitmaps). Check long sessions with `footprint <pid>` over time; idle
  should stay flat (~105-120 MB, ~160 MB with Home history, ~210 MB image-heavy).
