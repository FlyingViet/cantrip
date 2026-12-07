# AGENTS.md — Cantrip Gateway for Windows (`Clients/CantripGatewayMac/windows`)

Electron + Preact + TypeScript Windows client for paired Cantrip Mac hosts. See `README.md`, `../AGENTS.md`, and `../../../AGENTS.md` (source of truth for monorepo rules).

## Verification, Linter & Architecture Rules (see `../../../AGENTS.md`)
- **Required pre-commit linter:** run `make check` from the repo root before committing. It validates Swift↔Windows mascot parity (`mascot.ts`, `MascotCustomization.tsx`, `types.ts` vs `Clients/CantripIOS/Sources/CantripMascot.swift`), runs `npm run typecheck` here automatically when Windows or mascot files change, validates `docs/feature-map.json`, and runs the public-repo privacy scan.
- **Local checks:** run `npm run typecheck`, `npm test -- --run`, and `npm run build` in this directory before committing.
- **Feature Map & Parity:** keep `../../../docs/feature-map.json` and `README.md` current when adding or changing user-facing flows or host API contracts. A change spanning host/iOS/macOS and Gateway Windows belongs in one commit.

## Conventions
- Keep `contextIsolation` enabled and `nodeIntegration` disabled in renderer/webview surfaces; never weaken MCP App sandboxing (`clipboardWrite` is the only granted sandbox permission).
- Keep mascot moods, activities, styles, outfits, and wire types in exact parity with Swift (`Clients/CantripIOS/Sources/CantripMascot.swift` and `Sources/Cantrip/MascotLibrary.swift`).
