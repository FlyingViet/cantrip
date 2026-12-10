import { randomBytes, timingSafeEqual } from "node:crypto";
import { existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import * as http from "node:http";
import { homedir } from "node:os";
import { dirname, join } from "node:path";

export const AGY_HOOK_ENTRY_NAME = "cantrip-guardrail";
export const AGY_HOOK_PORT_VAR = "CANTRIP_AGY_HOOK_PORT";
export const AGY_HOOK_SECRET_VAR = "CANTRIP_AGY_HOOK_SECRET";
export const AGY_HOOK_HOST_PID_VAR = "CANTRIP_AGY_HOST_PID";

export interface AgyHookDecision {
  decision: "allow" | "auto_approve" | "deny";
  reason?: string;
}

export type AgyHookHandler = (request: Record<string, unknown>) => Promise<AgyHookDecision>;

export function agyHooksConfigPath(home = homedir()): string {
  return join(home, ".gemini", "config", "hooks.json");
}

/**
 * Generates a self-contained Node helper script invoked by Antigravity (`agy`) on PreToolUse.
 * - Standalone `agy` runs (no `CANTRIP_AGY_HOOK_PORT`) pass straight through (`{"decision":"allow"}`).
 * - Cantrip-launched `agy` runs POST the tool call to this session's loopback hook server with its
 *   per-session random bearer secret; any error fails closed (`{"decision":"deny", ...}`).
 */
export function agyHelperScriptSource(): string {
  return `// Cantrip Windows Host PreToolUse hook helper for Antigravity (agy).
const http = require("node:http");

function reply(obj) {
  process.stdout.write(JSON.stringify(obj) + "\\n");
  process.exit(0);
}

const rawPort = process.env.${AGY_HOOK_PORT_VAR} || "";
const secret = process.env.${AGY_HOOK_SECRET_VAR} || "";
const rawHostPid = process.env.${AGY_HOOK_HOST_PID_VAR} || "";
const port = Number(rawPort);
const hostPid = Number(rawHostPid);

// Only allow pass-through when NO Cantrip hook environment variables are present.
// Partial or malformed Cantrip env fails closed so tampering cannot bypass hooks.
if (!rawPort && !secret && !rawHostPid) {
  process.stdin.resume();
  process.stdin.on("end", () => reply({ decision: "allow" }));
  return;
}
if (!Number.isInteger(port) || port < 1 || port > 65535 || !secret) {
  process.stdin.resume();
  process.stdin.on("end", () => reply({ decision: "deny", reason: "Cantrip hook environment is incomplete or invalid." }));
  return;
}

const chunks = [];
process.stdin.on("data", (c) => chunks.push(c));
process.stdin.on("end", () => {
  const body = Buffer.concat(chunks);
  const req = http.request(
    {
      hostname: "127.0.0.1",
      port,
      path: "/hook",
      method: "POST",
      headers: {
        "content-type": "application/json",
        "content-length": body.length,
        "x-cantrip-hook-secret": secret,
      },
      timeout: 610_000,
    },
    (res) => {
      const out = [];
      res.on("data", (c) => out.push(c));
      res.on("end", () => {
        try {
          const parsed = JSON.parse(Buffer.concat(out).toString("utf8"));
          if (parsed && typeof parsed.decision === "string") {
            reply(parsed);
            return;
          }
        } catch {}
        reply({ decision: "deny", reason: "Cantrip sent an unreadable hook decision." });
      });
    },
  );
  req.on("timeout", () => {
    req.destroy();
    reply({ decision: "deny", reason: "Cantrip timed out waiting for tool approval." });
  });
  req.on("error", (err) => {
    if (hostPid > 1) {
      try {
        process.kill(hostPid, 0);
      } catch (e) {
        if (e && e.code === "ESRCH") {
          reply({
            decision: "deny",
            reason: "The Cantrip session that started this Antigravity run exited, so this tool call cannot be verified. Stop without retrying.",
          });
          return;
        }
      }
    }
    reply({ decision: "deny", reason: "Cantrip couldn't check this action (" + (err.code || err.message) + ")." });
  });
  req.end(body);
});
`;
}

function quoteCommandArg(value: string): string {
  if (process.platform === "win32") {
    return `"${value.replace(/"/g, '\\"')}"`;
  }
  return `'${value.replace(/'/g, "'\\''")}'`;
}

function escapeCmdPath(value: string): string {
  if (/[\r\n"]/.test(value)) {
    throw new Error("Executable or helper path contains unsafe characters.");
  }
  return value.replace(/%/g, "%%");
}

/**
 * Installs the helper script inside `helperDir` and ensures `~/.gemini/config/hooks.json` has
 * Cantrip's `cantrip-guardrail` entry while preserving any existing user hooks.
 * Wraps invocation with `ELECTRON_RUN_AS_NODE=1` so packaged Electron binaries run as pure Node.
 */
export function installAgyHook(options: {
  helperDir: string;
  nodeBinary?: string;
  homeDir?: string;
}): { helperPath: string; wrapperPath: string; configPath: string } {
  mkdirSync(options.helperDir, { recursive: true, mode: 0o700 });
  const helperPath = join(options.helperDir, "agy-hook.cjs");
  const script = agyHelperScriptSource();
  if (!existsSync(helperPath) || readFileSync(helperPath, "utf8") !== script) {
    const tmp = `${helperPath}.tmp`;
    writeFileSync(tmp, script, { mode: 0o600 });
    renameSync(tmp, helperPath);
  }

  const nodeExe = options.nodeBinary || process.execPath;
  const isWin = process.platform === "win32";
  const wrapperPath = join(options.helperDir, isWin ? "agy-hook.cmd" : "agy-hook.sh");
  const wrapperBody = isWin
    ? `@echo off\r\nsetlocal\r\nset "ELECTRON_RUN_AS_NODE=1"\r\n"${escapeCmdPath(nodeExe)}" "${escapeCmdPath(helperPath)}"\r\n`
    : `#!/bin/sh\nELECTRON_RUN_AS_NODE=1 exec ${quoteCommandArg(nodeExe)} ${quoteCommandArg(helperPath)}\n`;
  if (!existsSync(wrapperPath) || readFileSync(wrapperPath, "utf8") !== wrapperBody) {
    const tmp = `${wrapperPath}.tmp`;
    writeFileSync(tmp, wrapperBody, { mode: 0o700 });
    renameSync(tmp, wrapperPath);
  }

  const configPath = agyHooksConfigPath(options.homeDir);
  let root: Record<string, unknown> = {};
  if (existsSync(configPath)) {
    const raw = readFileSync(configPath, "utf8").trim();
    if (raw) {
      const parsed = JSON.parse(raw);
      if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
        throw new Error(`${configPath} is not a JSON object.`);
      }
      root = parsed as Record<string, unknown>;
    }
  }

  const command = quoteCommandArg(wrapperPath);
  const wanted = {
    enabled: true,
    PreToolUse: [
      {
        matcher: "*",
        hooks: [{ type: "command", command, timeout: 600 }],
      },
    ],
  };

  if (JSON.stringify(root[AGY_HOOK_ENTRY_NAME]) !== JSON.stringify(wanted)) {
    root[AGY_HOOK_ENTRY_NAME] = wanted;
    mkdirSync(dirname(configPath), { recursive: true });
    const tmp = `${configPath}.tmp`;
    writeFileSync(tmp, JSON.stringify(root, null, 2), { mode: 0o600 });
    renameSync(tmp, configPath);
  }

  return { helperPath, wrapperPath, configPath };
}

/**
 * Per-process loopback HTTP PreToolUse hook server for Antigravity on Windows and POSIX.
 */
export class AgyHookServer {
  private server: http.Server | null = null;
  readonly secret = randomBytes(24).toString("base64url");
  private listenPort = 0;

  constructor(private readonly handler: AgyHookHandler) {}

  get port(): number {
    return this.listenPort;
  }

  env(): Record<string, string> {
    return {
      [AGY_HOOK_PORT_VAR]: String(this.listenPort),
      [AGY_HOOK_SECRET_VAR]: this.secret,
      [AGY_HOOK_HOST_PID_VAR]: String(process.pid),
    };
  }

  start(): Promise<number> {
    return new Promise((resolvePromise, reject) => {
      const server = http.createServer((req, res) => {
        if (req.method !== "POST" || req.url !== "/hook") {
          res.writeHead(404, { "content-type": "application/json" });
          res.end(JSON.stringify({ decision: "deny", reason: "Not found." }));
          return;
        }
        const provided = String(req.headers["x-cantrip-hook-secret"] ?? "");
        const expectedBuf = Buffer.from(this.secret, "utf8");
        const providedBuf = Buffer.from(provided, "utf8");
        if (providedBuf.length !== expectedBuf.length || !timingSafeEqual(providedBuf, expectedBuf)) {
          res.writeHead(401, { "content-type": "application/json" });
          res.end(JSON.stringify({ decision: "deny", reason: "Unauthorized hook call." }));
          return;
        }
        const chunks: Buffer[] = [];
        let bytes = 0;
        let tooLarge = false;
        req.on("data", (chunk: Buffer) => {
          if (tooLarge) return;
          bytes += chunk.length;
          if (bytes > 8 * 1024 * 1024) {
            tooLarge = true;
            res.writeHead(413, { "content-type": "application/json" });
            res.end(JSON.stringify({ decision: "deny", reason: "Tool call payload exceeds 8 MiB limit." }));
            req.destroy();
            return;
          }
          chunks.push(chunk);
        });
        req.on("end", () => {
          if (tooLarge) return;
          let payload: Record<string, unknown>;
          try {
            const parsed = JSON.parse(Buffer.concat(chunks).toString("utf8"));
            if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) throw new Error("not object");
            payload = parsed as Record<string, unknown>;
          } catch {
            res.writeHead(200, { "content-type": "application/json" });
            res.end(JSON.stringify({ decision: "deny", reason: "Cantrip couldn't read this tool call." }));
            return;
          }
          void this.handler(payload)
            .then((decision) => {
              res.writeHead(200, { "content-type": "application/json" });
              res.end(JSON.stringify(decision));
            })
            .catch(() => {
              res.writeHead(200, { "content-type": "application/json" });
              res.end(JSON.stringify({ decision: "deny", reason: "Cantrip hook evaluation failed." }));
            });
        });
      });
      server.once("error", reject);
      server.listen(0, "127.0.0.1", () => {
        const addr = server.address();
        this.listenPort = typeof addr === "object" && addr ? addr.port : 0;
        this.server = server;
        resolvePromise(this.listenPort);
      });
    });
  }

  stop(): void {
    const srv = this.server;
    this.server = null;
    this.listenPort = 0;
    if (srv) {
      try { srv.close(); } catch { /* ignore */ }
    }
  }
}
