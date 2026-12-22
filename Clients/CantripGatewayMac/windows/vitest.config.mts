import { defineConfig } from "vitest/config";

// Component tests build Preact JSX, as the app bundle does (tsconfig.gateway.json, scripts/build-gateway.mjs).
export default defineConfig({
  oxc: { jsx: { runtime: "automatic", importSource: "preact" } },
  // The time limits only catch a hang. Tests that start two or three real hosts took up to 9.6 s on a
  // busy Windows CI runner, past the 5 s default.
  test: { globalSetup: ["tests/globalSetup.ts"], testTimeout: 30_000, hookTimeout: 30_000 },
});
