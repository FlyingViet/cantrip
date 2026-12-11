import { createHash, randomBytes, timingSafeEqual } from "node:crypto";
import { chmodSync, existsSync, mkdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import * as net from "node:net";
import { tmpdir, userInfo } from "node:os";
import { dirname, join } from "node:path";

export interface CliEndpointInfo {
  pipe: string;
  nonce: string;
  pid: number;
}

export interface CliCommandRequest {
  nonce: string;
  command: string;
  args?: string[];
  body?: Record<string, unknown>;
}

export interface CliCommandResponse {
  ok: boolean;
  data?: unknown;
  error?: string;
}

export type CliCommandHandler = (command: string, args: string[], body?: Record<string, unknown>) => Promise<CliCommandResponse> | CliCommandResponse;

const MAX_CLI_LINE_BYTES = 256 * 1024;

function sanitizePipeUser(): string {
  try {
    return userInfo().username.replace(/[^a-zA-Z0-9_-]/g, "_").slice(0, 24) || "user";
  } catch {
    return "user";
  }
}

/**
 * Local-only IPC server for the Windows/POSIX `cantrip` CLI:
 * - Windows: per-launch randomized Named Pipe (`\\.\pipe\cantrip-host-<user>-<hex>`) + per-launch
 *   random 32-byte nonce stored in `0o600` `cli-endpoint.json` inside userData (cleaned up on quit;
 *   never contains the DPAPI pairing token!).
 * - POSIX: owner-only `0o600` Unix domain socket + same per-launch nonce check.
 */
export class HostCliPipeServer {
  private server: net.Server | null = null;
  private endpointPath: string;
  private socketPath = "";
  private nonce = "";

  constructor(private readonly dataDir: string, private readonly handler: CliCommandHandler) {
    this.endpointPath = join(dataDir, "cli-endpoint.json");
  }

  get endpointFile(): string {
    return this.endpointPath;
  }

  async start(): Promise<CliEndpointInfo> {
    if (this.server && this.socketPath) {
      return { pipe: this.socketPath, nonce: this.nonce, pid: process.pid };
    }
    this.nonce = randomBytes(32).toString("base64url");
    const tag = randomBytes(4).toString("hex");
    if (process.platform === "win32") {
      this.socketPath = `\\\\.\\pipe\\cantrip-host-${sanitizePipeUser()}-${tag}`;
    } else {
      const candidate = join(this.dataDir, `cantrip-${tag}.sock`);
      // Unix domain socket paths are limited to ~104 bytes on macOS.
      this.socketPath = Buffer.byteLength(candidate) < 96
        ? candidate
        : join(tmpdir(), `cantrip-${process.pid}-${tag}.sock`);
      try { rmSync(this.socketPath, { force: true }); } catch { /* ignore */ }
    }

    const server = net.createServer((socket) => {
      let buf = "";
      let handled = false;
      socket.setTimeout(15_000, () => socket.destroy());
      socket.on("data", (chunk: Buffer) => {
        if (handled) return;
        buf += chunk.toString("utf8");
        if (Buffer.byteLength(buf) > MAX_CLI_LINE_BYTES) {
          socket.end(`${JSON.stringify({ ok: false, error: "CLI request too large." })}\n`);
          handled = true;
          return;
        }
        const nl = buf.indexOf("\n");
        if (nl === -1) return;
        handled = true;
        const raw = buf.slice(0, nl).trim();
        void this.dispatch(raw).then((reply) => {
          try { socket.end(`${JSON.stringify(reply)}\n`); } catch { /* ignore */ }
        });
      });
      socket.on("error", () => { /* ignore client disconnect */ });
    });

    await new Promise<void>((resolve, reject) => {
      server.once("error", reject);
      server.listen(this.socketPath, () => {
        server.removeListener("error", reject);
        resolve();
      });
    });
    if (process.platform !== "win32") {
      try { chmodSync(this.socketPath, 0o600); } catch { /* ignore */ }
    }
    this.server = server;

    const info: CliEndpointInfo = { pipe: this.socketPath, nonce: this.nonce, pid: process.pid };
    mkdirSync(dirname(this.endpointPath), { recursive: true, mode: 0o700 });
    const tmp = `${this.endpointPath}.tmp`;
    writeFileSync(tmp, JSON.stringify(info, null, 2), { mode: 0o600 });
    renameSync(tmp, this.endpointPath);
    return info;
  }

  private async dispatch(raw: string): Promise<CliCommandResponse> {
    let parsed: Partial<CliCommandRequest>;
    try {
      parsed = JSON.parse(raw) as Partial<CliCommandRequest>;
    } catch {
      return { ok: false, error: "Invalid JSON CLI request." };
    }
    const provided = typeof parsed.nonce === "string" ? parsed.nonce : "";
    if (!provided || !this.nonce) return { ok: false, error: "Unauthorized CLI session." };
    const a = createHash("sha256").update(provided, "utf8").digest();
    const b = createHash("sha256").update(this.nonce, "utf8").digest();
    if (!timingSafeEqual(a, b)) return { ok: false, error: "Unauthorized CLI session." };
    const cmd = typeof parsed.command === "string" ? parsed.command.trim() : "";
    if (!cmd) return { ok: false, error: "Missing CLI command." };
    const args = Array.isArray(parsed.args) ? parsed.args.map(String) : [];
    const body = parsed.body && typeof parsed.body === "object" && !Array.isArray(parsed.body) ? parsed.body : undefined;
    try {
      return await this.handler(cmd, args, body);
    } catch (error) {
      return { ok: false, error: error instanceof Error ? error.message : String(error) };
    }
  }

  async stop(): Promise<void> {
    const srv = this.server;
    this.server = null;
    if (srv) {
      await new Promise<void>((resolve) => srv.close(() => resolve()));
    }
    if (process.platform !== "win32" && this.socketPath) {
      try { rmSync(this.socketPath, { force: true }); } catch { /* ignore */ }
    }
    try { rmSync(this.endpointPath, { force: true }); } catch { /* ignore */ }
  }
}

/** Connects to a running local Cantrip Windows/POSIX host via `cli-endpoint.json` and runs one CLI command. */
export function sendCliCommand(
  endpointFile: string,
  command: string,
  args: string[] = [],
  body?: Record<string, unknown>,
  timeoutMs = 10_000,
): Promise<CliCommandResponse> {
  if (!existsSync(endpointFile)) {
    return Promise.resolve({ ok: false, error: "Cantrip host is not running on this machine." });
  }
  let info: CliEndpointInfo;
  try {
    info = JSON.parse(readFileSync(endpointFile, "utf8")) as CliEndpointInfo;
    if (!info.pipe || !info.nonce) throw new Error("Incomplete cli-endpoint.json");
  } catch {
    return Promise.resolve({ ok: false, error: "Could not read local Cantrip CLI endpoint." });
  }

  return new Promise((resolve) => {
    let done = false;
    let buf = "";
    const finish = (res: CliCommandResponse) => {
      if (done) return;
      done = true;
      clearTimeout(timer);
      socket.destroy();
      resolve(res);
    };
    const socket = net.createConnection(info.pipe);
    const timer = setTimeout(() => finish({ ok: false, error: "Timed out waiting for Cantrip host." }), timeoutMs);
    socket.once("connect", () => {
      const payload: CliCommandRequest = { nonce: info.nonce, command, args, ...(body ? { body } : {}) };
      socket.write(`${JSON.stringify(payload)}\n`, "utf8");
    });
    socket.on("data", (chunk: Buffer) => {
      buf += chunk.toString("utf8");
      const nl = buf.indexOf("\n");
      if (nl === -1) return;
      try {
        finish(JSON.parse(buf.slice(0, nl)) as CliCommandResponse);
      } catch {
        finish({ ok: false, error: "Host returned invalid CLI response." });
      }
    });
    socket.on("error", (err) => finish({ ok: false, error: `Could not connect to Cantrip host: ${err.message}` }));
    socket.on("end", () => {
      if (!done) finish({ ok: false, error: "Cantrip host closed the CLI connection." });
    });
  });
}

/** Renders a compact Unicode half-block terminal QR code from a boolean matrix. */
export function formatTerminalQR(modules: boolean[], size: number): string {
  const qz = 2;
  const full = size + qz * 2;
  const dark = (r: number, c: number) => {
    const mr = r - qz;
    const mc = c - qz;
    if (mr < 0 || mc < 0 || mr >= size || mc >= size) return false;
    return Boolean(modules[mr * size + mc]);
  };
  const lines: string[] = [];
  for (let r = 0; r < full; r += 2) {
    let line = "";
    for (let c = 0; c < full; c++) {
      const top = dark(r, c);
      const bot = r + 1 < full ? dark(r + 1, c) : false;
      line += top && bot ? "█" : top ? "▀" : bot ? "▄" : " ";
    }
    lines.push(line);
  }
  return lines.join("\n");
}
