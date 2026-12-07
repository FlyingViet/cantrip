# Cantrip Windows

## Purpose

Native-feeling Windows counterpart to FlyingViet/cantrip: a keyboard-first AI
launcher summoned with Alt+Space.

## Stack

- Electron 41
- TypeScript 7
- Vite 8
- Vitest 4
- Plain DOM/CSS renderer (no UI framework)

## Commands

- `npm install` — install dependencies
- `npm run dev` — build and launch the app
- `npm test` — run unit tests
- `npm run typecheck` — type-check main, preload, shared, and renderer code
- `npm run build` — production build
- `npm run package:win` — create a Windows NSIS installer

## Architecture

- `src/main/` owns all OS access, process spawning, global shortcuts, and IPC.
- `src/preload/` exposes a narrow context-isolated API.
- `src/renderer/` is an unprivileged launcher UI.
- `src/shared/` contains pure types, matching, math, and unit conversion logic.

## Monorepo Verification & Parity Rules (see `../AGENTS.md`)

- **Required pre-commit linter:** run `make check` from the repo root before committing. It automatically runs `npm run typecheck` in `windows/` when Windows or mascot files change, checks cross-platform mascot/contract parity, validates `docs/feature-map.json`, and runs the public-repo privacy scan.
- **Feature Map & Parity:** keep `windows/PARITY.md` and root `../docs/feature-map.json` updated when user-facing features or host contracts change. Run `npm test` and `npm run typecheck` here alongside root `make check`.

## Conventions

- Keep `contextIsolation` enabled and `nodeIntegration` disabled.
- Never expose arbitrary Electron or Node APIs to the renderer.
- Validate all IPC input in the main process.
- Keep privileged behavior explicit: shell commands require `!`; agent actions
  require the user-controlled action toggle.
- Add or update unit tests for pure launcher behavior.
