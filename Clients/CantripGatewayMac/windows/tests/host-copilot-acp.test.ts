import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import { acpToolToAction, runCopilotACP, type BackendRunEvent } from "../src/main/host/backends";
import { defaultHostConfig } from "../src/main/host/hostConfig";
import { AgentPolicyStore, CantripHookEngine } from "../src/main/host/policyAndHooks";

const tempDirs: string[] = [];
function makeTempDir(prefix: string): string {
  const dir = mkdtempSync(join(tmpdir(), prefix));
  tempDirs.push(dir);
  return dir;
}

afterEach(() => {
  while (tempDirs.length) rmSync(tempDirs.pop()!, { recursive: true, force: true });
});

describe("Copilot ACP JSON-RPC 2.0 runner with per-tool policy/hook gating", () => {
  it("normalizes ACP tool calls for execute, edit, delete, read, fetch, and mcp", () => {
    const dir = makeTempDir("cantrip-acp-norm-");
    const exec = acpToolToAction({ kind: "execute", rawInput: { command: "git", args: ["status", "-s"] } }, dir);
    expect(exec.kind).toBe("shell");
    expect(exec.command).toBe("git status -s");
    expect(acpToolToAction({ kind: "edit", locations: [{ path: join(dir, "a.ts") }] }, dir).kind).toBe("write");
    const del = acpToolToAction({ kind: "delete", locations: [{ path: join(dir, "old.ts") }] }, dir);
    expect(del.kind).toBe("shell");
    expect(del.paths).toContain(join(dir, "old.ts"));
    expect(acpToolToAction({ kind: "read", locations: [{ path: join(dir, "a.ts") }] }, dir).readOnly).toBe(true);
    const fetchAct = acpToolToAction({ kind: "fetch", rawInput: { url: "https://example.com" } }, dir);
    expect(fetchAct.kind).toBe("url");
    expect(fetchAct.url).toBe("https://example.com");
    expect(acpToolToAction({ kind: "other", title: "homelab/status" }, dir).kind).toBe("mcp");
  });

  it("streams ACP updates, enforces AgentPolicyStore on session/request_permission, and refuses fs/read_text_file", async () => {
    const dir = makeTempDir("cantrip-acp-e2e-");
    const workdir = join(dir, "repo");
    const mockServer = join(dir, "mock-copilot-acp.cjs");

    writeFileSync(
      mockServer,
      `
const readline = require("node:readline");
const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
const send = (obj) => process.stdout.write(JSON.stringify(obj) + "\\n");

let promptID = null;
const results = {};

rl.on("line", (line) => {
  if (!line.trim()) return;
  const msg = JSON.parse(line);

  if (msg.method === "initialize") {
    send({ jsonrpc: "2.0", id: msg.id, result: { protocolVersion: 1 } });
  } else if (msg.method === "session/new") {
    send({ jsonrpc: "2.0", id: msg.id, result: { sessionId: "acp-sess-1" } });
  } else if (msg.method === "session/prompt") {
    promptID = msg.id;
    send({ jsonrpc: "2.0", method: "session/update", params: { update: { sessionUpdate: "agent_thought_chunk", content: { text: "Planning..." } } } });
    send({ jsonrpc: "2.0", method: "session/update", params: { update: { sessionUpdate: "plan", entries: [{ status: "in_progress", content: "Checking permissions" }] } } });
    // Ask permission for 1 allowed safe command, 1 policy-denied sudo command, and 1 forbidden fs/read_text_file.
    send({
      jsonrpc: "2.0",
      id: 101,
      method: "session/request_permission",
      params: {
        toolCall: { toolCallId: "tc-1", kind: "execute", title: "git status", rawInput: { command: "git status" } },
        options: [
          { kind: "allow_once", optionId: "opt-allow" },
          { kind: "reject_once", optionId: "opt-reject" },
        ],
      },
    });
    send({
      jsonrpc: "2.0",
      id: 102,
      method: "session/request_permission",
      params: {
        toolCall: { toolCallId: "tc-2", kind: "execute", title: "sudo rm -rf /", rawInput: { command: "sudo rm -rf /" } },
        options: [
          { kind: "allow_once", optionId: "opt-allow" },
          { kind: "reject_once", optionId: "opt-reject" },
        ],
      },
    });
    send({ jsonrpc: "2.0", id: 103, method: "fs/read_text_file", params: { path: "/etc/passwd" } });
  } else if (msg.id === 101 || msg.id === 102 || msg.id === 103) {
    results[msg.id] = msg;
    if (results[101] && results[102] && results[103]) {
      send({
        jsonrpc: "2.0",
        method: "session/update",
        params: {
          update: {
            sessionUpdate: "agent_message_chunk",
            content: {
              text: JSON.stringify({
                safe: results[101].result?.outcome?.optionId,
                sudo: results[102].result?.outcome?.optionId,
                fsErr: results[103].error?.code,
              }),
            },
          },
        },
      });
      send({ jsonrpc: "2.0", id: promptID, result: { stopReason: "end_turn" } });
      process.exit(0);
    }
  }
});
`,
      "utf8",
    );

    const policy = new AgentPolicyStore(join(dir, "policy.json"));
    const hooks = new CantripHookEngine(dir);
    const events: BackendRunEvent[] = [];

    await new Promise<void>((resolve, reject) => {
      runCopilotACP(
        { executable: process.execPath, prefixArgs: [mockServer] },
        {
          tabID: "T1",
          backend: "Copilot",
          prompt: "Check tools",
          workdir,
          model: "",
          effort: "",
          contextTier: "",
          allowActions: true,
          previousTurns: [],
          config: defaultHostConfig(),
          localAPIKey: "",
          hostDataDir: dir,
          checkTool: async (action) => {
            const out = await hooks.evaluatePreToolUse(
              action,
              { tabID: "T1", workdir, backend: "Copilot", tabKind: "regular", allowActions: true },
              policy,
            );
            return out.kind === "allow"
              ? { allow: true, decidedBy: out.by }
              : { allow: false, reason: out.kind === "deny" ? out.reason : "Needs approval", decidedBy: "policy" };
          },
        },
        (ev) => {
          events.push(ev);
          if (ev.type === "done") resolve();
          if (ev.type === "failure") reject(new Error(ev.message));
        },
      );
    });

    expect(events.some((e) => e.type === "session" && e.sessionID === "acp-sess-1")).toBe(true);
    expect(events.some((e) => e.type === "thinkingDelta" && e.text.includes("Planning"))).toBe(true);
    expect(events.some((e) => e.type === "status" && e.text.includes("Checking permissions"))).toBe(true);
    const text = events.filter((e) => e.type === "textDelta").map((e) => (e as { text: string }).text).join("");
    const parsed = JSON.parse(text) as { safe: string; sudo: string; fsErr: number };
    expect(parsed.safe).toBe("opt-allow");
    expect(parsed.sudo).toBe("opt-reject");
    expect(parsed.fsErr).toBe(-32601);
  }, 15_000);
});
