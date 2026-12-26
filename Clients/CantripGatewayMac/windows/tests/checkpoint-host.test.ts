import { mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import type { SecretBox } from "../src/main/store";
import { runClaudeStream, runCodexStream, type BackendRunRequest, type HostBackendRuntime } from "../src/main/host/backends";
import { CHECKPOINT_TOOL_NAME, checkpointPolicyFromEnvironment, checkpointRequestNote, type CheckpointSegmentRecord } from "../src/main/host/checkpointEngine";
import { HostRunJournal, type JournalEvent } from "../src/main/host/runJournal";
import { WindowsHostServer } from "../src/main/host/server";
import { supportsCheckpoints, turnCapabilities } from "../src/main/host/turnEvents";

/**
 * Context checkpoints in the Windows host's turn loop (`Specs/turn-events/capabilities.v1.json`
 * names these tests as the proof of the Windows rows). The long turns run through the real
 * Claude Code and Codex runners against scripted CLIs, and through the real session and its
 * HTTP API: the request goes into the running turn, each call's size comes from the CLI, and
 * the continuation starts a new CLI session from the checkpoint.
 */

const CHECKPOINT = [
  "Stopping here for the checkpoint.",
  "",
  "```cantrip-checkpoint",
  "Goal: run every step of the sweep and report the totals",
  "State: the steps so far are done and verified",
  "Open waits: none",
  "Next steps: run the next step, then report the totals",
  "Evidence: every step so far printed ok",
  "```",
].join("\n");

/**
 * For the turns that start real CLIs or hosts. How long they take is up to the machine: half a
 * second when it is quiet, ten times that beside a build. So the test has no clock of its own.
 * Each step it waits for has one and says what didn't come: a request, `waitFor`, `noteMissing`.
 */
const ENDS_WITH_ITS_STEPS = { timeout: 0 };
const REQUEST_MS = 30_000;

/** The ceiling the turns run with. */
const CEILING = 60_000;

const tempDirs: string[] = [];
const cleanups: Array<() => Promise<void>> = [];
const savedEnv: Record<string, string | undefined> = {};
const POLICY_ENV = ["CANTRIP_CONTEXT_CHECKPOINTS", "CANTRIP_CHECKPOINT_CONTEXT_TOKENS", "CANTRIP_CHECKPOINT_MIN_TOOL_CALLS"];

function makeTempDir(prefix: string): string {
  const dir = mkdtempSync(join(tmpdir(), prefix));
  tempDirs.push(dir);
  return dir;
}

function fakeBox(): SecretBox {
  return {
    isEncryptionAvailable: () => true,
    encryptString: (value) => Buffer.from(`enc:${value}`, "utf8"),
    decryptString: (value) => value.toString("utf8").replace(/^enc:/, ""),
  };
}

async function waitFor(check: () => Promise<boolean>, timeoutMs = 30_000): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (await check()) return;
    await new Promise((resolve) => setTimeout(resolve, 20));
  }
  throw new Error("Timed out waiting");
}

function journalLines(dir: string, tab: string): JournalEvent[] {
  const file = (readdirSync(dir, { recursive: true }) as string[]).find((name) => name.toLowerCase().endsWith(`${tab.toLowerCase()}.jsonl`));
  return file ? jsonLines(join(dir, file)) as unknown as JournalEvent[] : [];
}

function jsonLines(path: string): Array<Record<string, unknown>> {
  let text = "";
  try {
    text = readFileSync(path, "utf8");
  } catch {
    return [];
  }
  return text.split("\n").filter(Boolean).map((line) => JSON.parse(line) as Record<string, unknown>);
}

/**
 * Shared by both scripted CLIs: the step counter in a file, and the log.
 *
 * A real step takes seconds, so a note sent while a tool runs is there before the next model
 * call. A scripted step takes milliseconds: on a busy machine the CLI ran a dozen of them before
 * it read the note, and too few were left for a second checkpoint. `afterTool` keeps the real
 * order. The tool of a call at the ceiling ends once the note is in; a note that never comes is
 * logged as `noteMissing` and fails the turn's checks.
 *
 * Each CLI process names itself with an ID of its own. Its process ID can't tell it from an
 * earlier one: the host waits for a CLI to exit before it starts the next, and a busy Windows PC
 * sometimes gives a freed process ID out again. So here they all have the same one, the worst case.
 */
function preamble(dir: string, name: string, total: number): string {
  return `
Object.defineProperty(process, "pid", { value: 4242 });
const RUN = require("node:crypto").randomUUID();
const fs = require("node:fs");
const readline = require("node:readline");
const STATE = ${JSON.stringify(join(dir, `${name}-steps`))}, LOG = ${JSON.stringify(join(dir, `${name}.jsonl`))};
const TOTAL = ${total}, CHECKPOINT = ${JSON.stringify(CHECKPOINT)};
const log = (entry) => fs.appendFileSync(LOG, JSON.stringify({ run: RUN, ...entry }) + "\\n");
const send = (obj) => process.stdout.write(JSON.stringify(obj) + "\\n");
const done = () => { try { return parseInt(fs.readFileSync(STATE, "utf8"), 10) || 0; } catch { return 0; } };
let characters = 0, results = 0, asked = false;
function afterTool(context, next) {
  const deadline = Date.now() + 10000;
  (function poll() {
    if (context < ${CEILING} || asked) return void setTimeout(next, 3);
    if (Date.now() >= deadline) { log({ event: "noteMissing", context }); return void next(); }
    setTimeout(poll, 3);
  })();
}
`;
}

/**
 * Claude Code in stream-json mode: one assistant message (with its `usage`) and one tool call
 * per step. A user message written to stdin while the turn runs is read at the next step.
 */
function fakeClaude(dir: string, total: number): string {
  const path = join(dir, "fake-claude.cjs");
  writeFileSync(path, `${preamble(dir, "claude", total)}
const session = "claude-session-" + RUN;
log({ event: "start", argv: process.argv.slice(2) });
let running = false;
function finish(text) {
  running = false;
  send({ type: "stream_event", session_id: session, event: { type: "content_block_delta", delta: { type: "text_delta", text } } });
  send({ type: "result", session_id: session, is_error: false, result: text, usage: { input_tokens: 10, output_tokens: 5, cache_read_input_tokens: 0 } });
}
function step() {
  if (!running) return;
  const context = 20000 + Math.floor(characters / 4) + results;
  log({ event: "call", context });
  const usage = { input_tokens: 1500, cache_creation_input_tokens: 500, cache_read_input_tokens: context - 2000 };
  if (asked) {
    asked = false;
    send({ type: "assistant", session_id: session, message: { id: "msg-checkpoint-" + context, usage, content: [] } });
    return finish(CHECKPOINT);
  }
  const number = done();
  if (number >= TOTAL) {
    send({ type: "assistant", session_id: session, message: { id: "msg-final", usage, content: [] } });
    return finish("All " + TOTAL + " steps ran.\\n\\nSummary: sweep finished.");
  }
  fs.writeFileSync(STATE, String(number + 1));
  const id = "toolu_" + (number + 1);
  const message = { id: "msg-" + (number + 1), usage, content: [{ type: "tool_use", id, name: "Bash", input: { command: "echo step " + (number + 1) } }] };
  // With partial messages on, the CLI repeats a message once per content block.
  send({ type: "assistant", session_id: session, message });
  send({ type: "assistant", session_id: session, message });
  setTimeout(() => {
    send({ type: "user", session_id: session, message: { content: [{ type: "tool_result", tool_use_id: id, content: "ok" }] } });
    results += 4000;
    afterTool(context, step);
  }, 3);
}
readline.createInterface({ input: process.stdin, crlfDelay: Infinity }).on("line", (line) => {
  if (!line.trim()) return;
  const message = JSON.parse(line);
  if (message.type !== "user") return;
  const text = String(message.message.content);
  characters += text.length;
  if (running) {
    log({ event: "midTurn", text });
    if (text.includes("\`\`\`cantrip-checkpoint")) asked = true;
    return;
  }
  log({ event: "prompt", text });
  running = true;
  setTimeout(step, 3);
});
`, "utf8");
  return path;
}

/** `codex app-server`: one `thread/tokenUsage/updated` and one command per step; `turn/steer` takes the note. */
function fakeCodex(dir: string, total: number): string {
  const path = join(dir, "fake-codex.cjs");
  writeFileSync(path, `${preamble(dir, "codex", total)}
log({ event: "start", argv: process.argv.slice(2) });
let running = false, turn = 0;
const note = (method, params) => send({ jsonrpc: "2.0", method, params });
function finish(text) {
  running = false;
  note("item/agentMessage/delta", { itemId: "msg-" + turn, delta: text });
  note("turn/completed", { threadId: "thread-" + RUN, turn: { id: "turn-" + turn, status: "completed", error: null } });
}
function step() {
  if (!running) return;
  const context = 20000 + Math.floor(characters / 4) + results;
  log({ event: "call", context });
  note("thread/tokenUsage/updated", { tokenUsage: { last: { inputTokens: context, cachedInputTokens: context - 2000, outputTokens: 50 } } });
  if (asked) { asked = false; return finish(CHECKPOINT); }
  const number = done();
  if (number >= TOTAL) return finish("All " + TOTAL + " steps ran.\\n\\nSummary: sweep finished.");
  fs.writeFileSync(STATE, String(number + 1));
  const item = { type: "commandExecution", id: "exec-" + (number + 1), command: "echo step " + (number + 1) };
  note("item/started", { item: { ...item, status: "inProgress" } });
  setTimeout(() => {
    note("item/completed", { item: { ...item, status: "completed", aggregatedOutput: "ok", exitCode: 0 } });
    results += 4000;
    afterTool(context, step);
  }, 3);
}
readline.createInterface({ input: process.stdin, crlfDelay: Infinity }).on("line", (line) => {
  if (!line.trim()) return;
  const message = JSON.parse(line);
  const reply = (result) => send({ jsonrpc: "2.0", id: message.id, result });
  if (message.method === "initialize") reply({ userAgent: "fake/0.166.0" });
  else if (message.method === "thread/start") { log({ event: "thread/start" }); reply({ thread: { id: "thread-" + RUN } }); }
  else if (message.method === "thread/resume") { log({ event: "thread/resume", thread: message.params.threadId }); reply({ thread: { id: message.params.threadId } }); }
  else if (message.method === "turn/start") {
    const text = message.params.input[0].text;
    characters += text.length;
    log({ event: "prompt", text });
    turn += 1;
    reply({ turn: { id: "turn-" + turn, status: "inProgress" } });
    running = true;
    setTimeout(step, 3);
  } else if (message.method === "turn/steer") {
    const text = message.params.input[0].text;
    characters += text.length;
    log({ event: "midTurn", text, expectedTurnId: message.params.expectedTurnId, thread: message.params.threadId });
    if (text.includes("\`\`\`cantrip-checkpoint")) asked = true;
    reply({ turnId: "turn-" + turn });
  } else if (message.id !== undefined && message.method) reply({});
});
`, "utf8");
  return path;
}

interface Detail {
  session: {
    isStreaming: boolean;
    messages: Array<{
      role: string;
      text: string;
      activities: Array<{ id: string; title: string; toolName: string; state: string; input?: string; output?: string }>;
      promptUsage?: { modelCalls: number; inputTokens: number; checkpoints?: number; segments?: CheckpointSegmentRecord[] };
    }>;
  };
}

async function startHost(runtime: HostBackendRuntime, backend: "Claude Code" | "Codex" | "Copilot") {
  const dir = makeTempDir("cantrip-checkpoint-host-");
  const host = new WindowsHostServer({ dataDir: dir, secretBox: fakeBox(), backendRuntime: runtime, loopbackPortOverride: 0 });
  host.configStore.update({ backend, allowActions: true });
  await host.start();
  cleanups.push(() => host.stop());
  const base = `http://127.0.0.1:${host.loopbackPort}`;
  const headers = { authorization: `Bearer ${host.token}`, "content-type": "application/json" };
  const workdir = makeTempDir("cantrip-checkpoint-work-");
  const created = await (await fetch(`${base}/api/v1/sessions`, { method: "POST", headers, body: JSON.stringify({ workdir }), signal: AbortSignal.timeout(REQUEST_MS) })).json() as {
    session: { id: string };
  };
  const tab = created.session.id;
  const runTurn = async (text: string): Promise<Detail> => {
    await fetch(`${base}/api/v1/sessions/${tab}/messages`, { method: "POST", headers, body: JSON.stringify({ text, mode: "auto" }), signal: AbortSignal.timeout(REQUEST_MS) });
    let detail!: Detail;
    await waitFor(async () => {
      detail = await (await fetch(`${base}/api/v1/sessions/${tab}`, { headers, signal: AbortSignal.timeout(REQUEST_MS) })).json() as Detail;
      return !detail.session.isStreaming && detail.session.messages.some((m) => m.role === "assistant" && m.text.length > 0);
    });
    return detail;
  };
  return { host, dir, tab, runTurn };
}

/** The checks every checkpointed Windows turn passes. Returns the number of checkpoints. */
function expectCheckpointed(detail: Detail, steps: number, log: Array<Record<string, unknown>>): number {
  const user = detail.session.messages.filter((m) => m.role === "user");
  const replies = detail.session.messages.filter((m) => m.role === "assistant");
  expect(user).toHaveLength(1);
  expect(replies).toHaveLength(1);
  const reply = replies[0];
  expect(reply.text.endsWith("Summary: sweep finished.")).toBe(true);
  const markers = reply.activities.filter((a) => a.toolName === CHECKPOINT_TOOL_NAME);
  expect(markers.length).toBeGreaterThanOrEqual(2);
  expect(markers.map((m) => m.title)).toEqual(markers.map((_, i) => `Checkpoint ${i + 1}: continued in a fresh context`));
  expect(markers.every((m) => m.output?.includes("Next steps: run the next step"))).toBe(true);
  expect(reply.activities.filter((a) => a.toolName !== CHECKPOINT_TOOL_NAME)).toHaveLength(steps);

  // The turn's record, as the session serves it and the run journal keeps it.
  const usage = user[0].promptUsage;
  expect(usage?.checkpoints).toBe(markers.length);
  const segments = usage?.segments ?? [];
  expect(segments).toHaveLength(markers.length + 1);
  expect(segments.map((s) => s.index)).toEqual(segments.map((_, i) => i));
  expect(segments.reduce((sum, s) => sum + s.toolCalls, 0)).toBe(steps);
  expect(segments.slice(0, -1).every((s) => s.endedBy === "context")).toBe(true);
  expect(segments[segments.length - 1].endedBy).toBeNull();
  expect(segments.some((s) => s.estimated)).toBe(false);

  // Each CLI session's own sizes: reported per call, and small again after every checkpoint.
  const contexts = new Map<string, number[]>();
  for (const entry of log) {
    if (entry.event !== "call") continue;
    const list = contexts.get(entry.run as string) ?? [];
    list.push(entry.context as number);
    contexts.set(entry.run as string, list);
  }
  const sessions = [...contexts.values()];
  expect(sessions).toHaveLength(markers.length + 1);
  sessions.forEach((calls, index) => {
    expect(segments[index].firstContextTokens).toBe(calls[0]);
    expect(segments[index].peakContextTokens).toBe(Math.max(...calls));
    if (index > 0) expect(calls[0]).toBeLessThan(Math.max(...sessions[index - 1]) / 2);
    // Asked at the first call that reaches the ceiling: only the checkpoint's own call follows.
    if (index < sessions.length - 1) expect(calls.filter((context) => context >= CEILING)).toHaveLength(2);
  });
  expect(log.filter((e) => e.event === "noteMissing")).toEqual([]);

  // The request went into the running turn, once per checkpoint, and every later session
  // opened with the checkpoint and the original request.
  const notes = log.filter((e) => e.event === "midTurn").map((e) => String(e.text));
  expect(notes).toEqual(markers.map(() => checkpointRequestNote("context")));
  const prompts = log.filter((e) => e.event === "prompt").map((e) => String(e.text));
  expect(prompts).toHaveLength(markers.length + 1);
  prompts.slice(1).forEach((prompt, index) => {
    expect(prompt).toContain(`part ${index + 2} of the same turn`);
    expect(prompt).toContain("Goal: run every step of the sweep and report the totals");
    expect(prompt).toContain(`Run all ${steps} steps of the sweep`);
  });
  return markers.length;
}

beforeEach(() => {
  for (const name of POLICY_ENV) savedEnv[name] = process.env[name];
  // A small ceiling, so a scripted turn of a few dozen steps passes it more than once.
  process.env.CANTRIP_CHECKPOINT_CONTEXT_TOKENS = String(CEILING);
  process.env.CANTRIP_CHECKPOINT_MIN_TOOL_CALLS = "8";
  delete process.env.CANTRIP_CONTEXT_CHECKPOINTS;
});

afterEach(async () => {
  while (cleanups.length) await cleanups.pop()!();
  for (const name of POLICY_ENV) {
    if (savedEnv[name] === undefined) delete process.env[name];
    else process.env[name] = savedEnv[name];
  }
  while (tempDirs.length) rmSync(tempDirs.pop()!, { recursive: true, force: true });
});

describe("context checkpoints on the Windows host", () => {
  it("reads its policy from the environment within the ranges the Mac accepts", () => {
    expect(checkpointPolicyFromEnvironment({})).toEqual({});
    expect(checkpointPolicyFromEnvironment({ CANTRIP_CHECKPOINT_CONTEXT_TOKENS: "60000", CANTRIP_CHECKPOINT_MIN_TOOL_CALLS: "8" }))
      .toEqual({ contextTokens: 60_000, minToolCalls: 8 });
    expect(checkpointPolicyFromEnvironment({ CANTRIP_CHECKPOINT_CONTEXT_TOKENS: "5", CANTRIP_CHECKPOINT_MIN_TOOL_CALLS: "0" })).toEqual({});
    expect(checkpointPolicyFromEnvironment({ CANTRIP_CHECKPOINT_CONTEXT_TOKENS: "many" })).toEqual({});
    expect(checkpointPolicyFromEnvironment({ CANTRIP_CONTEXT_CHECKPOINTS: "0" })).toEqual({ enabled: false });
  });

  it("checkpoints a long Claude Code turn: the request goes in over stdin and each new segment is a new session", ENDS_WITH_ITS_STEPS, async () => {
    const steps = 31;
    let script = "";
    const runtime: HostBackendRuntime = {
      run: (req, onEvent) => runClaudeStream({ executable: process.execPath, prefixArgs: [script], path: script }, req, onEvent),
    };
    const { dir, runTurn } = await startHost(runtime, "Claude Code");
    script = fakeClaude(dir, steps);
    const detail = await runTurn(`Run all ${steps} steps of the sweep and report the totals.`);
    const log = jsonLines(join(dir, "claude.jsonl"));
    const checkpoints = expectCheckpointed(detail, steps, log);
    expect(checkpoints).toBe(2);
    // Native reset: no continuation resumes the session before it.
    const starts = log.filter((e) => e.event === "start").map((e) => e.argv as string[]);
    expect(starts).toHaveLength(checkpoints + 1);
    expect(starts.some((argv) => argv.includes("--resume"))).toBe(false);
    // A repeated assistant message is one model call, not two.
    const segments = detail.session.messages.find((m) => m.role === "user")!.promptUsage!.segments!;
    expect(segments.reduce((sum, s) => sum + s.modelCalls, 0)).toBe(log.filter((e) => e.event === "call").length);
    console.log(`checkpoint host (Windows, Claude Code): ${steps} tool calls, ${segments.length} segments, ${checkpoints} checkpoints, `
      + `context ${segments.map((s) => `${s.firstContextTokens}->${s.peakContextTokens}`).join(", ")}`);
  });

  it("checkpoints a long Codex turn: the request goes in with turn/steer and each new segment is a new thread", ENDS_WITH_ITS_STEPS, async () => {
    const steps = 33;
    let script = "";
    const runtime: HostBackendRuntime = {
      run: (req, onEvent) => runCodexStream({ executable: process.execPath, prefixArgs: [script], path: script }, req, onEvent),
    };
    const { dir, runTurn } = await startHost(runtime, "Codex");
    script = fakeCodex(dir, steps);
    const detail = await runTurn(`Run all ${steps} steps of the sweep and report the totals.`);
    const log = jsonLines(join(dir, "codex.jsonl"));
    const checkpoints = expectCheckpointed(detail, steps, log);
    expect(checkpoints).toBe(3);
    // The steer names the running turn of this thread.
    for (const steer of log.filter((e) => e.event === "midTurn")) {
      expect(steer.expectedTurnId).toBe("turn-1");
      expect(steer.thread).toBe(`thread-${steer.run}`);
    }
    // Native reset: a new thread per segment, never a resumed one.
    expect(log.filter((e) => e.event === "thread/start")).toHaveLength(checkpoints + 1);
    expect(log.filter((e) => e.event === "thread/resume")).toHaveLength(0);
    const segments = detail.session.messages.find((m) => m.role === "user")!.promptUsage!.segments!;
    console.log(`checkpoint host (Windows, Codex): ${steps} tool calls, ${segments.length} segments, ${checkpoints} checkpoints, `
      + `context ${segments.map((s) => `${s.firstContextTokens}->${s.peakContextTokens}`).join(", ")}`);
  });

  it("leaves a turn alone on a backend with no way to deliver the request, and when checkpoints are off", ENDS_WITH_ITS_STEPS, async () => {
    expect(supportsCheckpoints(turnCapabilities("Copilot"))).toBe(false);
    expect(supportsCheckpoints(turnCapabilities("Antigravity"))).toBe(false);
    const steers: string[] = [];
    const requests: BackendRunRequest[] = [];
    // A long, large turn that even offers a steer: the capability table decides, not the handle.
    const runtime: HostBackendRuntime = {
      run(req, onEvent) {
        requests.push(req);
        let step = 0;
        const timer = setInterval(() => {
          step += 1;
          onEvent({ type: "modelCall", inputTokens: 20_000 + step * 6_000 });
          if (step > 20) {
            clearInterval(timer);
            onEvent({ type: "textDelta", text: "All 20 steps ran.\n\nSummary: sweep finished." });
            onEvent({ type: "done" });
            return;
          }
          onEvent({ type: "activity", activity: { id: `step-${step}`, title: `Step ${step}`, toolName: "shell", state: "running" } });
          onEvent({ type: "activity", activity: { id: `step-${step}`, title: `Step ${step}`, toolName: "shell", state: "succeeded", output: "ok" } });
        }, 2);
        return {
          cancel() { clearInterval(timer); },
          steer(text) { steers.push(text); return Promise.resolve(true); },
        };
      },
    };
    const copilot = await startHost(runtime, "Copilot");
    const kept = await copilot.runTurn("Run all 20 steps of the sweep and report the totals.");
    expect(steers).toEqual([]);
    expect(requests).toHaveLength(1);
    expect(kept.session.messages.find((m) => m.role === "user")?.promptUsage?.checkpoints).toBeUndefined();
    expect(kept.session.messages.find((m) => m.role === "assistant")?.activities.some((a) => a.toolName === CHECKPOINT_TOOL_NAME)).toBe(false);

    // A tab holding an active resource lease is not asked to checkpoint while the lease lives.
    const leased = await startHost(runtime, "Claude Code");
    const acquired = leased.host.autonomy.acquireLease({ resource: "gpu-bench", ownerLabel: "test", ownerTabID: leased.tab });
    expect(acquired.status).toBe(201);
    steers.length = 0;
    await leased.runTurn("Run all 20 steps of the sweep and report the totals.");
    expect(steers).toEqual([]);

    // The same turn on Claude Code without a lease is asked; with checkpoints switched off it is not.
    process.env.CANTRIP_CONTEXT_CHECKPOINTS = "0";
    const off = await startHost(runtime, "Claude Code");
    await off.runTurn("Run all 20 steps of the sweep and report the totals.");
    expect(steers).toEqual([]);
    delete process.env.CANTRIP_CONTEXT_CHECKPOINTS;
    const on = await startHost(runtime, "Claude Code");
    await on.runTurn("Run all 20 steps of the sweep and report the totals.");
    expect(steers).toEqual([checkpointRequestNote("context")]);
  });

  it("a steering note sent during a turn runs next, says it is unread, and outlives a restart of the host", ENDS_WITH_ITS_STEPS, async () => {
    const note = `Keep the newest fifty builds. ${"Check each folder first. ".repeat(40)}END-OF-NOTE`;
    const prompts: string[] = [];
    let finish: (() => void) | undefined;
    const runtime: HostBackendRuntime = {
      run: (req, onEvent) => {
        prompts.push(req.prompt);
        finish = () => { onEvent({ type: "textDelta", text: "Done." }); onEvent({ type: "done" }); };
        return { cancel() {} };
      },
    };
    const { host, dir, tab } = await startHost(runtime, "Claude Code");
    const call = async (path: string, body: unknown) => (await fetch(`http://127.0.0.1:${host.loopbackPort}/api/v1/sessions/${tab}/${path}`, {
      method: "POST", headers: { authorization: `Bearer ${host.token}`, "content-type": "application/json" }, body: JSON.stringify(body), signal: AbortSignal.timeout(REQUEST_MS),
    })).json() as Promise<Record<string, unknown>>;
    await call("messages", { text: "Run the sweep.", mode: "auto" });
    await waitFor(async () => prompts.length === 1);
    await call("messages", { text: "Then write the report.", mode: "queue" });
    const answer = await call("steer", { message: note });
    expect(answer).toMatchObject({ delivery: "queued_at_front", status: "queued", read: false });
    expect(String(answer.summary)).toContain("not read yet");

    // What a host started again from this journal would run, in order.
    const events = journalLines(dir, tab);
    const restored = HostRunJournal.replay(events)!.queued.map((q) => q.text);
    expect(restored).toHaveLength(2);
    expect(restored[0]).toContain(note);
    expect(restored[1]).toBe("Then write the report.");

    finish!();
    await waitFor(async () => prompts.length === 2);
    expect(prompts[1]).toContain(note);
    finish!();
    await waitFor(async () => prompts.length === 3);
    finish!();
  });
});
