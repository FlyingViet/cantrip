import { execFile } from "node:child_process";
import { existsSync, readFileSync } from "node:fs";
import { homedir } from "node:os";
import path from "node:path";
import { promisify } from "node:util";
import type { HostBackendKind, HostConfig } from "./hostConfig";

const execFileAsync = promisify(execFile);

export type CLIBackendID = "copilot" | "claude" | "antigravity" | "codex";

export interface CommandSpec {
  executable: string;
  prefixArgs: string[];
  path: string;
}

export interface CommandResult {
  stdout: string;
  stderr: string;
  code: number | null;
  timedOut: boolean;
  error?: string;
}

export interface HostBackendHealth {
  id: CLIBackendID;
  name: string;
  state: "ready" | "signedOut" | "outOfQuota" | "notInstalled" | "unknown";
  summary: string;
  path?: string;
  version?: string;
  signedIn?: boolean;
  account?: string;
  authMethod?: string;
  checkedAt?: string;
  checking?: boolean;
  unavailable?: boolean;
  problem?: string;
  signIn?: {
    mode: "deviceCode" | "terminal";
    command: string;
    hint: string;
    message?: string;
  };
  update?: {
    state: "idle" | "updating";
    message?: string;
    at?: string;
    outcome?: "updated" | "upToDate" | "failed";
    auto: boolean;
    canUpdate: boolean;
  };
}

export interface HostGitHubAuth {
  state: "signedIn" | "needsSignIn" | "signedOut" | "notInstalled" | "unknown";
  host?: string;
  login?: string;
  checkedAt?: string;
  checking?: boolean;
}

export const CLI_BACKEND_NAMES: Record<CLIBackendID, string> = {
  copilot: "Copilot CLI",
  claude: "Claude Code",
  antigravity: "Antigravity",
  codex: "Codex",
};

const CLI_COMMAND_NAMES: Record<CLIBackendID, string> = {
  copilot: "copilot",
  claude: "claude",
  antigravity: "agy",
  codex: "codex",
};

const SIGN_IN_COMMANDS: Record<CLIBackendID, { mode: "deviceCode" | "terminal"; command: string; hint: string }> = {
  copilot: { mode: "terminal", command: "copilot login", hint: "Run `copilot login` in a terminal on this PC to sign in to GitHub Copilot." },
  claude: { mode: "terminal", command: "claude auth login", hint: "Run `claude auth login` in a terminal on this PC to sign in to Claude Code." },
  antigravity: { mode: "terminal", command: "agy auth login", hint: "Run `agy auth login` in a terminal on this PC to sign in to Antigravity." },
  codex: { mode: "terminal", command: "codex login", hint: "Run `codex login` in a terminal on this PC to sign in to OpenAI Codex." },
};

// eslint-disable-next-line no-control-regex
export const ANSI_PATTERN = /[\u001B\u009B][[\]()#;?]*(?:(?:(?:[a-zA-Z\d]*(?:;[-a-zA-Z\d/#&.:=?%@~_]+)*)?\u0007)|(?:(?:\d{1,4}(?:;\d{0,4})*)?[\dA-PR-TZcf-nq-uy=><~]))/g;

export function stripAnsi(text: string): string {
  return text.replace(ANSI_PATTERN, "");
}

/** Ends a process and its entire child tree on Windows (`taskkill /T /F`) or POSIX. */
export function killTree(child: { pid?: number; kill(signal?: NodeJS.Signals): boolean }, signal: NodeJS.Signals = "SIGTERM"): void {
  if (!child.pid) {
    try { child.kill(signal); } catch { /* exited */ }
    return;
  }
  if (process.platform === "win32") {
    execFile("taskkill", ["/pid", String(child.pid), "/T", "/F"], { windowsHide: true }, (error) => {
      if (error) {
        try { child.kill("SIGKILL"); } catch { /* exited */ }
      }
    });
    return;
  }
  try {
    child.kill(signal);
  } catch { /* exited */ }
}

async function locateOnWindows(command: string): Promise<string[]> {
  try {
    const { stdout } = await execFileAsync("where.exe", [command], { windowsHide: true, timeout: 5_000 });
    return stdout.split(/\r?\n/).map((line) => line.trim()).filter(Boolean);
  } catch {
    return [];
  }
}

async function locateOnPosix(command: string): Promise<string[]> {
  const dirs = (process.env.PATH ?? "")
    .split(":")
    .concat([path.join(homedir(), ".local", "bin"), "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"])
    .filter(Boolean);
  const found: string[] = [];
  for (const dir of dirs) {
    const candidate = path.join(dir, command);
    if (existsSync(candidate) && !found.includes(candidate)) found.push(candidate);
  }
  return found;
}

/** Resolves a CLI command without ever invoking a shell (unwraps Windows npm `.cmd` shims to `node.exe`). */
export async function resolveCommandSpec(command: string, customPath = ""): Promise<CommandSpec | null> {
  const trimmed = customPath.trim();
  if (trimmed && existsSync(trimmed)) {
    return unwrapCommandPath(trimmed);
  }
  if (process.platform === "win32") {
    const matches = await locateOnWindows(command);
    const native = matches.find((file) => [".exe", ".com"].includes(path.extname(file).toLowerCase()));
    if (native) return { executable: native, prefixArgs: [], path: native };
    const shim = matches.find((file) => [".cmd", ".bat"].includes(path.extname(file).toLowerCase()));
    if (shim && existsSync(shim)) return unwrapCommandPath(shim);
    const localFallbacks = [
      path.join(process.env.APPDATA ?? "", "npm", `${command}.cmd`),
      path.join(process.env.LOCALAPPDATA ?? "", "Programs", command, `${command}.exe`),
      path.join(homedir(), ".local", "bin", `${command}.exe`),
    ];
    for (const candidate of localFallbacks) {
      if (candidate && existsSync(candidate)) {
        const spec = await unwrapCommandPath(candidate);
        if (spec) return spec;
      }
    }
    return null;
  }
  const matches = await locateOnPosix(command);
  if (matches.length > 0) return { executable: matches[0], prefixArgs: [], path: matches[0] };
  return null;
}

async function unwrapCommandPath(filePath: string): Promise<CommandSpec | null> {
  if (!existsSync(filePath)) return null;
  const ext = path.extname(filePath).toLowerCase();
  if (process.platform === "win32" && (ext === ".cmd" || ext === ".bat")) {
    try {
      const contents = readFileSync(filePath, "utf8");
      const scriptMatch = contents.match(/"%dp0%\\([^"]+?\.m?js)"/i);
      if (scriptMatch) {
        const script = path.resolve(path.dirname(filePath), scriptMatch[1]);
        if (existsSync(script)) {
          const localNode = path.join(path.dirname(filePath), "node.exe");
          const nodeExe = existsSync(localNode)
            ? localNode
            : (await locateOnWindows("node")).find((f) => f.toLowerCase().endsWith(".exe")) ?? process.execPath;
          return { executable: nodeExe, prefixArgs: [script], path: filePath };
        }
      }
    } catch {
      return null;
    }
    return null;
  }
  return { executable: filePath, prefixArgs: [], path: filePath };
}

export function runCLI(
  spec: CommandSpec,
  args: string[],
  timeoutMs: number,
  options: { cwd?: string; closeStdin?: boolean; env?: NodeJS.ProcessEnv } = {},
): Promise<CommandResult> {
  return new Promise((resolvePromise) => {
    let settled = false;
    let timedOut = false;
    let timer: ReturnType<typeof setTimeout> | undefined;
    const finish = (result: CommandResult) => {
      if (settled) return;
      settled = true;
      if (timer) clearTimeout(timer);
      resolvePromise(result);
    };
    try {
      const child = execFile(
        spec.executable,
        [...spec.prefixArgs, ...args],
        {
          cwd: options.cwd && existsSync(options.cwd) ? options.cwd : homedir(),
          env: { ...process.env, NO_COLOR: "1", TERM: "dumb", ...(options.env ?? {}) },
          windowsHide: true,
          maxBuffer: 2 * 1024 * 1024,
          encoding: "utf8",
        },
        (error, stdout, stderr) => {
          const err = error as (Error & { code?: number | string | null }) | null;
          const startErr = typeof err?.code === "string" && err.code !== "ERR_CHILD_PROCESS_STDIO_MAXBUFFER";
          finish({
            stdout: String(stdout ?? ""),
            stderr: String(stderr ?? ""),
            code: timedOut ? null : err ? (typeof err.code === "number" ? err.code : null) : 0,
            timedOut,
            error: !timedOut && startErr ? String(err.code) : undefined,
          });
        },
      );
      if (options.closeStdin) child.stdin?.end();
      timer = setTimeout(() => {
        timedOut = true;
        killTree(child, "SIGKILL");
        finish({ stdout: "", stderr: "", code: null, timedOut: true });
      }, timeoutMs);
    } catch (error) {
      finish({ stdout: "", stderr: "", code: null, timedOut: false, error: error instanceof Error ? error.message : String(error) });
    }
  });
}

function parseVersion(text: string): string | undefined {
  const clean = stripAnsi(text).trim();
  const match = clean.match(/\b(\d+\.\d+(?:\.\d+)?(?:-[A-Za-z0-9.]+)?)\b/);
  return match?.[1];
}

function firstLine(text: string): string {
  return stripAnsi(text).split(/\r?\n/).map((l) => l.trim()).find(Boolean) ?? "";
}

export function customPathForBackend(config: HostConfig, id: CLIBackendID): string {
  switch (id) {
    case "claude": return config.claudePath;
    case "copilot": return config.copilotPath;
    case "antigravity": return config.agyPath;
    case "codex": return config.codexPath;
  }
}

export function cliIDForHostBackend(kind: HostBackendKind): CLIBackendID | null {
  switch (kind) {
    case "Claude Code": return "claude";
    case "Copilot": return "copilot";
    case "Codex": return "codex";
    case "Antigravity": return "antigravity";
    case "Local Model": return null;
  }
}

export interface ModelCatalogEntry {
  id: string;
  reasoningEfforts?: string[];
  contextTiers?: string[];
}

export class HostBackendMonitor {
  private health = new Map<CLIBackendID, HostBackendHealth>();
  private github: HostGitHubAuth = { state: "unknown" };
  private agyModels: ModelCatalogEntry[] = [
    { id: "gemini-4-neon-xhigh", reasoningEfforts: ["low", "medium", "high", "xhigh"] },
    { id: "gemini-4-neon-high", reasoningEfforts: ["low", "medium", "high", "xhigh"] },
    { id: "gemini-4-neon-medium", reasoningEfforts: ["low", "medium", "high", "xhigh"] },
    { id: "gemini-4-carbon-low", reasoningEfforts: ["low", "medium", "high"] },
    { id: "claude-opus-5-5-high", reasoningEfforts: ["low", "medium", "high"] },
    { id: "claude-sonnet-5-5-medium", reasoningEfforts: ["low", "medium", "high"] },
  ];
  private revision = 1;
  private timer: ReturnType<typeof setInterval> | null = null;

  constructor(private readonly getConfig: () => HostConfig) {
    for (const id of ["copilot", "claude", "antigravity", "codex"] as CLIBackendID[]) {
      this.health.set(id, {
        id,
        name: CLI_BACKEND_NAMES[id],
        state: "unknown",
        summary: "Not checked yet",
        signIn: SIGN_IN_COMMANDS[id],
        update: { state: "idle", auto: true, canUpdate: false },
      });
    }
  }

  start(): void {
    void this.checkAll();
    this.timer = setInterval(() => void this.checkAll(), 30 * 60_000);
    this.timer.unref();
  }

  stop(): void {
    if (this.timer) {
      clearInterval(this.timer);
      this.timer = null;
    }
  }

  modelsFor(kind: HostBackendKind): ModelCatalogEntry[] {
    switch (kind) {
      case "Claude Code":
        return [
          { id: "default", reasoningEfforts: ["low", "medium", "high", "xhigh"] },
          { id: "opus", reasoningEfforts: ["low", "medium", "high", "xhigh"] },
          { id: "sonnet", reasoningEfforts: ["low", "medium", "high"] },
          { id: "haiku", reasoningEfforts: ["low", "medium", "high"] },
        ];
      case "Copilot":
        return [
          { id: "claude-opus-5.5", reasoningEfforts: ["low", "medium", "high", "xhigh"], contextTiers: ["default", "long_context"] },
          { id: "claude-sonnet-5.5", reasoningEfforts: ["low", "medium", "high"], contextTiers: ["default", "long_context"] },
          { id: "gpt-5.6-sol", reasoningEfforts: ["low", "medium", "high", "xhigh"], contextTiers: ["default", "long_context"] },
          { id: "gemini-4-neon", reasoningEfforts: ["low", "medium", "high", "xhigh"], contextTiers: ["default", "long_context"] },
        ];
      case "Codex":
        return [
          { id: "gpt-6-luna", reasoningEfforts: ["low", "medium", "high", "xhigh"] },
          { id: "gpt-5.6-terra", reasoningEfforts: ["low", "medium", "high", "xhigh"] },
        ];
      case "Antigravity":
        return this.agyModels;
      case "Local Model": {
        const configured = this.getConfig().localModel.trim();
        return configured ? [{ id: configured }] : [];
      }
    }
  }

  async resolveBackendCLI(kind: HostBackendKind): Promise<CommandSpec | null> {
    const id = cliIDForHostBackend(kind);
    if (!id) return null;
    return resolveCommandSpec(CLI_COMMAND_NAMES[id], customPathForBackend(this.getConfig(), id));
  }

  async checkAll(): Promise<void> {
    await Promise.all([
      ...(["copilot", "claude", "antigravity", "codex"] as CLIBackendID[]).map((id) => this.checkOne(id)),
      this.checkGitHub(),
    ]);
  }

  async checkOne(id: CLIBackendID): Promise<void> {
    const current = this.health.get(id)!;
    this.health.set(id, { ...current, checking: true });
    this.revision += 1;

    const config = this.getConfig();
    const spec = await resolveCommandSpec(CLI_COMMAND_NAMES[id], customPathForBackend(config, id));
    const checkedAt = new Date().toISOString();
    if (!spec) {
      this.health.set(id, {
        id,
        name: CLI_BACKEND_NAMES[id],
        state: "notInstalled",
        summary: `${CLI_COMMAND_NAMES[id]} was not found on PATH`,
        checkedAt,
        checking: false,
        unavailable: true,
        signIn: SIGN_IN_COMMANDS[id],
        update: { state: "idle", auto: config.backendAutoUpdate, canUpdate: false },
      });
      this.revision += 1;
      return;
    }

    const verRes = await runCLI(spec, ["--version"], 12_000, { closeStdin: true });
    const version = parseVersion(`${verRes.stdout}\n${verRes.stderr}`);
    let signedIn: boolean | undefined;
    let account: string | undefined;
    let state: HostBackendHealth["state"] = "ready";
    let summary = version ? `Installed (${version})` : "Installed";

    if (id === "claude") {
      const auth = await runCLI(spec, ["auth", "status"], 12_000, { closeStdin: true });
      const combined = `${auth.stdout}\n${auth.stderr}`;
      if (auth.code === 0 && /loggedIn["']?\s*:\s*true|authenticated|signed in/i.test(combined)) {
        signedIn = true;
        summary = version ? `Ready (${version})` : "Ready";
      } else if (/not logged in|loggedIn["']?\s*:\s*false|sign in/i.test(combined)) {
        signedIn = false;
        state = "signedOut";
        summary = "Signed out";
      }
    } else if (id === "antigravity") {
      const modelsRes = await runCLI(spec, ["models"], 15_000, { closeStdin: true });
      if (modelsRes.code === 0) {
        const discovered: ModelCatalogEntry[] = [];
        for (const line of stripAnsi(modelsRes.stdout).split(/\r?\n/)) {
          const parts = line.split("\t").map((p) => p.trim());
          if (parts.length === 2 && /^[A-Za-z0-9][A-Za-z0-9._-]*$/.test(parts[0])) {
            discovered.push({ id: parts[0], reasoningEfforts: ["low", "medium", "high", "xhigh"] });
          }
        }
        if (discovered.length > 0) this.agyModels = discovered;
        signedIn = true;
        summary = version ? `Ready (${version})` : "Ready";
      } else if (/not logged in|login|sign in/i.test(`${modelsRes.stdout}\n${modelsRes.stderr}`)) {
        signedIn = false;
        state = "signedOut";
        summary = "Signed out";
      }
    } else if (id === "codex") {
      const auth = await runCLI(spec, ["login", "status"], 12_000, { closeStdin: true });
      const combined = `${auth.stdout}\n${auth.stderr}`;
      if (auth.code === 0 && /logged in/i.test(combined)) {
        signedIn = true;
        summary = version ? `Ready (${version})` : "Ready";
      } else if (/not logged in/i.test(combined)) {
        signedIn = false;
        state = "signedOut";
        summary = "Signed out";
      }
    } else if (id === "copilot") {
      signedIn = verRes.code === 0 ? true : undefined;
      summary = version ? `Ready (${version})` : "Ready";
    }

    this.health.set(id, {
      id,
      name: CLI_BACKEND_NAMES[id],
      state,
      summary,
      path: spec.path,
      version,
      signedIn,
      account,
      checkedAt,
      checking: false,
      unavailable: state === "signedOut",
      signIn: SIGN_IN_COMMANDS[id],
      update: {
        ...(current.update ?? { state: "idle", auto: config.backendAutoUpdate }),
        auto: config.backendAutoUpdate,
        canUpdate: true,
      },
    });
    this.revision += 1;
  }

  async checkGitHub(): Promise<void> {
    this.github = { ...this.github, checking: true };
    const spec = await resolveCommandSpec("gh");
    const checkedAt = new Date().toISOString();
    if (!spec) {
      this.github = { state: "notInstalled", checkedAt, checking: false };
      this.revision += 1;
      return;
    }
    const res = await runCLI(spec, ["auth", "status", "--hostname", "github.com"], 12_000, { closeStdin: true });
    const text = stripAnsi(`${res.stdout}\n${res.stderr}`);
    const match = text.match(/Logged in to github\.com account\s+([^\s(]+)/i);
    if (res.code === 0 && match) {
      this.github = { state: "signedIn", host: "github.com", login: match[1], checkedAt, checking: false };
    } else {
      this.github = { state: "signedOut", host: "github.com", checkedAt, checking: false };
    }
    this.revision += 1;
  }

  async updateCLI(id: CLIBackendID): Promise<string> {
    const config = this.getConfig();
    const spec = await resolveCommandSpec(CLI_COMMAND_NAMES[id], customPathForBackend(config, id));
    if (!spec) return `${CLI_BACKEND_NAMES[id]} is not installed on this PC.`;
    const prev = this.health.get(id)!;
    const beforeVersion = prev.version;
    this.health.set(id, {
      ...prev,
      update: { state: "updating", message: `Updating ${CLI_BACKEND_NAMES[id]}…`, auto: config.backendAutoUpdate, canUpdate: false },
    });
    this.revision += 1;

    const res = await runCLI(spec, ["update"], 10 * 60_000, { closeStdin: true });
    await this.checkOne(id);
    const after = this.health.get(id)!;
    const at = new Date().toISOString();
    const outcome = res.code === 0
      ? (beforeVersion && after.version && beforeVersion !== after.version ? "updated" : "upToDate")
      : "failed";
    const message = outcome === "updated"
      ? `Updated ${beforeVersion} → ${after.version}`
      : outcome === "upToDate"
        ? `Up to date (${after.version ?? "latest"})`
        : firstLine(`${res.stderr}\n${res.stdout}`) || `Update exited with code ${res.code ?? "?"}`;
    this.health.set(id, {
      ...after,
      update: { state: "idle", message, at, outcome, auto: config.backendAutoUpdate, canUpdate: true },
    });
    this.revision += 1;
    return message;
  }

  snapshot(message?: string): Record<string, unknown> {
    const config = this.getConfig();
    return {
      backends: (["copilot", "claude", "antigravity", "codex"] as CLIBackendID[]).map((id) => this.health.get(id)!),
      checkInterval: 1800,
      revision: this.revision,
      github: this.github,
      autoUpdate: config.backendAutoUpdate,
      updateInterval: 21600,
      ...(message ? { message } : {}),
    };
  }

  async handleAction(body: Record<string, unknown>): Promise<{ status: number; body: Record<string, unknown> }> {
    const action = typeof body.action === "string" ? body.action : "";
    const id = typeof body.id === "string" ? (body.id as CLIBackendID) : undefined;
    if (action === "check") {
      if (id) await this.checkOne(id);
      else await this.checkAll();
      return { status: 200, body: this.snapshot() };
    }
    if (action === "update" && id) {
      const msg = await this.updateCLI(id);
      return { status: 200, body: this.snapshot(msg) };
    }
    if (action === "signIn" && id) {
      const info = SIGN_IN_COMMANDS[id];
      return { status: 200, body: this.snapshot(info.hint) };
    }
    if (action === "cancelSignIn" && id) {
      return { status: 200, body: this.snapshot("No sign-in is running.") };
    }
    return { status: 400, body: { error: "Unsupported backends action." } };
  }
}
