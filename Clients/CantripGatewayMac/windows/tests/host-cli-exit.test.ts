import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import {
  runClaudeStream,
  runCodexStream,
  runCopilotACP,
  type BackendRunEvent,
  type BackendRunHandle,
  type BackendRunRequest,
} from "../src/main/host/backends";
import type { CommandSpec } from "../src/main/host/cliDiscovery";
import { defaultHostConfig } from "../src/main/host/hostConfig";

/**
 * A turn ends only after its CLI process has exited. The session treats `done` as "the turn is
 * over": it starts the next checkpoint segment or queued turn, and callers may remove the work
 * directory. A CLI still running at that point holds the directory as its current directory, which
 * Windows refuses to delete (EPERM, seen in CI on tests/checkpoint-host.test.ts), and may still be
 * writing the session the next turn resumes. Each scripted CLI records its pid; when the runner
 * reports the turn's end, that process must be gone.
 */

const tempDirs: string[] = [];
function makeTempDir(prefix: string): string {
  const dir = mkdtempSync(join(tmpdir(), prefix));
  tempDirs.push(dir);
  return dir;
}

afterEach(() => {
  while (tempDirs.length) rmSync(tempDirs.pop()!, { recursive: true, force: true });
});

function alive(pid: number): boolean {
  try {
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
}

function request(backend: BackendRunRequest["backend"], workdir: string, dataDir: string): BackendRunRequest {
  return {
    tabID: "T1",
    backend,
    prompt: "Say hi",
    workdir,
    model: "",
    effort: "",
    contextTier: "",
    allowActions: true,
    previousTurns: [],
    config: defaultHostConfig(),
    localAPIKey: "",
    hostDataDir: dataDir,
    checkTool: async () => ({ allow: true, decidedBy: "policy" }),
  };
}

type Runner = (spec: CommandSpec, req: BackendRunRequest, onEvent: (event: BackendRunEvent) => void) => BackendRunHandle;

/**
 * Runs one turn against a scripted CLI and returns the terminal event, whether the CLI was still
 * alive when it arrived, and the work directory (removed afterwards, as the host tests do).
 */
async function runOnce(runner: Runner, backend: BackendRunRequest["backend"], body: string) {
  const dir = makeTempDir("cantrip-cli-exit-");
  const workdir = makeTempDir("cantrip-cli-exit-work-");
  const pidFile = join(dir, "pid");
  const script = join(dir, "fake-cli.cjs");
  writeFileSync(script, `
const fs = require("node:fs");
const readline = require("node:readline");
fs.writeFileSync(${JSON.stringify(pidFile)}, String(process.pid));
const send = (obj) => process.stdout.write(JSON.stringify(obj) + "\\n");
const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
${body}
`, "utf8");
  const started = Date.now();
  const terminal = await new Promise<{ event: BackendRunEvent; stillRunning: boolean }>((resolve) => {
    runner({ executable: process.execPath, prefixArgs: [script], path: script }, request(backend, workdir, dir), (event) => {
      if (event.type !== "done" && event.type !== "failure") return;
      const pid = Number(readFileSync(pidFile, "utf8"));
      resolve({ event, stillRunning: alive(pid) });
    });
  });
  // The work directory goes the moment the turn is over, as tests/checkpoint-host.test.ts does.
  rmSync(workdir, { recursive: true, force: true });
  return { ...terminal, elapsedMs: Date.now() - started };
}

describe("a CLI turn ends only after its process has exited", () => {
  it("Claude Code: the result line closes stdin, and done waits for the CLI to finish shutting down", async () => {
    // The real CLI flushes its session and exits after stdin closes; this one takes 300 ms.
    const { event, stillRunning } = await runOnce(runClaudeStream, "Claude Code", `
rl.on("line", (line) => {
  if (!line.trim()) return;
  send({ type: "result", session_id: "s1", is_error: false, result: "hi", usage: { input_tokens: 1, output_tokens: 1 } });
});
rl.on("close", () => setTimeout(() => process.exit(0), 300));
`);
    expect(event.type).toBe("done");
    expect(stillRunning).toBe(false);
  });

  it("Claude Code: a CLI that ignores the closed stdin is ended after the grace period, then done arrives", async () => {
    const { event, stillRunning, elapsedMs } = await runOnce(runClaudeStream, "Claude Code", `
rl.on("line", (line) => {
  if (!line.trim()) return;
  send({ type: "result", session_id: "s1", is_error: false, result: "hi", usage: { input_tokens: 1, output_tokens: 1 } });
});
setInterval(() => {}, 1000);
`);
    expect(event.type).toBe("done");
    expect(stillRunning).toBe(false);
    expect(elapsedMs).toBeLessThan(10_000);
  }, 20_000);

  it("Codex: turn/completed ends the app-server, and done waits for it to exit", async () => {
    const { event, stillRunning } = await runOnce(runCodexStream, "Codex", `
rl.on("line", (line) => {
  if (!line.trim()) return;
  const m = JSON.parse(line);
  const reply = (result) => send({ jsonrpc: "2.0", id: m.id, result });
  if (m.method === "initialize") reply({ userAgent: "fake/0.166.0" });
  else if (m.method === "thread/start") reply({ thread: { id: "thread-1" } });
  else if (m.method === "turn/start") {
    reply({ turn: { id: "turn-1", status: "inProgress" } });
    send({ jsonrpc: "2.0", method: "item/agentMessage/delta", params: { itemId: "m1", delta: "hi" } });
    send({ jsonrpc: "2.0", method: "turn/completed", params: { threadId: "thread-1", turn: { id: "turn-1", status: "completed", error: null } } });
  } else if (m.id !== undefined && m.method) reply({});
});
`);
    expect(event.type).toBe("done");
    expect(stillRunning).toBe(false);
  });

  it("Copilot: the prompt reply ends the ACP server, and done waits for it to exit", async () => {
    const { event, stillRunning } = await runOnce(runCopilotACP, "Copilot", `
rl.on("line", (line) => {
  if (!line.trim()) return;
  const m = JSON.parse(line);
  const reply = (result) => send({ jsonrpc: "2.0", id: m.id, result });
  if (m.method === "initialize") reply({ protocolVersion: 1 });
  else if (m.method === "session/new") reply({ sessionId: "acp-1" });
  else if (m.method === "session/prompt") {
    send({ jsonrpc: "2.0", method: "session/update", params: { sessionId: "acp-1", update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "hi" } } } });
    reply({ stopReason: "end_turn" });
  }
});
`);
    expect(event.type).toBe("done");
    expect(stillRunning).toBe(false);
  });
});
