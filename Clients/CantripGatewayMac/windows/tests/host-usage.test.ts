import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { expect, it } from "vitest";
import { fullInput, runClaudeStream, type BackendRunEvent } from "../src/main/host/backends";
import { defaultHostConfig } from "../src/main/host/hostConfig";

/** Claude Code and Antigravity report cached tokens beside `input_tokens`; a turn was recorded with more cached than input. */
it("counts cached tokens as part of a turn's input", () => {
  expect(fullInput({ input_tokens: 40, cache_read_tokens: 900 })).toEqual({ inputTokens: 940, cachedInputTokens: 900 });
  expect(fullInput({ input_tokens: 2, cache_creation_input_tokens: 100, cache_read_input_tokens: 900 }))
    .toEqual({ inputTokens: 1002, cachedInputTokens: 900 });
  expect(fullInput({ input_tokens: 7 })).toEqual({ inputTokens: 7, cachedInputTokens: 0 });
});

it("Claude Code: the turn's usage event holds its whole input", async () => {
  const dir = mkdtempSync(join(tmpdir(), "cantrip-usage-"));
  try {
    const script = join(dir, "fake-cli.cjs");
    writeFileSync(script, `
const rl = require("node:readline").createInterface({ input: process.stdin });
rl.on("line", (line) => {
  if (!line.trim()) return;
  process.stdout.write(JSON.stringify({ type: "result", session_id: "s1", is_error: false, result: "hi",
    usage: { input_tokens: 2, cache_creation_input_tokens: 100, cache_read_input_tokens: 900, output_tokens: 5 } }) + "\\n");
});
rl.on("close", () => process.exit(0));
`);
    const events = await new Promise<BackendRunEvent[]>((resolve) => {
      const seen: BackendRunEvent[] = [];
      runClaudeStream({ executable: process.execPath, prefixArgs: [script], path: script }, {
        tabID: "T1", backend: "Claude Code", prompt: "Say hi", workdir: dir, model: "", effort: "", contextTier: "",
        allowActions: true, previousTurns: [], config: defaultHostConfig(), localAPIKey: "", hostDataDir: dir,
        checkTool: async () => ({ allow: true, decidedBy: "policy" }),
      }, (event) => {
        seen.push(event);
        if (event.type === "done" || event.type === "failure") resolve(seen);
      });
    });
    expect(events.filter((event) => event.type === "usage"))
      .toEqual([{ type: "usage", inputTokens: 1002, cachedInputTokens: 900, outputTokens: 5 }]);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});
