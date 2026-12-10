import { spawn, type ChildProcessWithoutNullStreams } from "node:child_process";
import { randomUUID } from "node:crypto";
import { existsSync } from "node:fs";
import { homedir } from "node:os";
import { killTree } from "./cliDiscovery";

const MAX_BUFFER_CHARS = 180_000;
const SENTINEL_PREFIX = "__CANTRIP_EXIT_";
const SENTINEL_REGEX = /__CANTRIP_EXIT_(-?\d+)__/g;

// Windows PowerShell 5.1 buffers redirected stdin under `-Command -`, and blocks on redirected
// stdin before running `-EncodedCommand` unless `-InputFormat None` is passed. Use raw UTF-8
// StreamReader/StreamWriter over the standard pipe handles so `windowsHide: true` never hits
// invalid-console-handle errors and every command streams and flushes line-by-line immediately.
const WINDOWS_SHELL_LOOP = [
  "$__in = New-Object System.IO.StreamReader([Console]::OpenStandardInput(), [System.Text.Encoding]::UTF8)",
  "$__utf8 = New-Object System.Text.UTF8Encoding($false)",
  "$__out = New-Object System.IO.StreamWriter([Console]::OpenStandardOutput(), $__utf8)",
  "$__out.AutoFlush = $true",
  "$__err = New-Object System.IO.StreamWriter([Console]::OpenStandardError(), $__utf8)",
  "$__err.AutoFlush = $true",
  "while (($__line = $__in.ReadLine()) -ne $null) {",
  "  if (-not $__line) { continue }",
  "  $__cmd = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($__line))",
  "  $global:LASTEXITCODE = $null",
  "  $__errBefore = $error.Count",
  "  $__ce = 0",
  "  try {",
  "    Invoke-Expression $__cmd | ForEach-Object {",
  "      if ($_ -is [string]) { $__out.WriteLine($_) }",
  "      else { $__out.WriteLine(($_ | Out-String).TrimEnd()) }",
  "    }",
  "    $__ce = if ($null -ne $LASTEXITCODE) { [int]$LASTEXITCODE } elseif ($error.Count -gt $__errBefore) { 1 } else { 0 }",
  "  } catch {",
  "    $__err.WriteLine($_.ToString())",
  "    $__ce = 1",
  "  }",
  `  $__out.WriteLine("${SENTINEL_PREFIX}" + $__ce + "__")`,
  "}",
].join("\n");

export interface HostTerminalSnapshot {
  epoch: string;
  start: number;
  end: number;
  text: string;
  reset: boolean;
  isRunning: boolean;
  agentCommandRunning: boolean;
  history: string[];
  workdir: string;
}

/**
 * Persistent per-tab shell (`powershell.exe` on Windows, `/bin/sh` on POSIX) matching macOS
 * `PersistentShell.swift` and Gateway Windows' `src/gateway/state/terminal.ts` offset protocol.
 */
export class HostTerminalSession {
  private child: ChildProcessWithoutNullStreams | null = null;
  private epoch = randomUUID();
  private outputPoints: string[] = [];
  private outputBase = 0;
  private history: string[] = [];
  private running = false;
  private pendingLine = "";
  private workdir: string;
  private pendingCompletions: Array<(exitCode: number) => void> = [];

  constructor(workdir: string) {
    this.workdir = workdir && existsSync(workdir) ? workdir : homedir();
  }

  get isRunning(): boolean {
    return this.running;
  }

  setWorkdir(dir: string): void {
    if (dir && existsSync(dir)) this.workdir = dir;
  }

  private ensureStarted(): void {
    if (this.child && !this.child.killed && this.child.exitCode === null) return;
    const isWin = process.platform === "win32";
    const executable = isWin ? "powershell.exe" : "/bin/sh";
    const args = isWin
      ? ["-NoLogo", "-NoProfile", "-NonInteractive", "-InputFormat", "None", "-EncodedCommand", Buffer.from(WINDOWS_SHELL_LOOP, "utf16le").toString("base64")]
      : [];
    const cwd = existsSync(this.workdir) ? this.workdir : homedir();

    const proc = spawn(executable, args, {
      cwd,
      env: { ...process.env, NO_COLOR: "1", TERM: "dumb" },
      windowsHide: true,
      stdio: ["pipe", "pipe", "pipe"],
    });
    this.child = proc;

    const onChunk = (chunk: Buffer) => {
      this.consume(chunk.toString("utf8"));
    };
    proc.stdout.on("data", onChunk);
    proc.stderr.on("data", onChunk);
    proc.stdin.on("error", () => { /* ignore EPIPE if shell exits */ });
    proc.on("close", () => {
      if (this.child === proc) {
        this.child = null;
        this.running = false;
        this.flushPendingCompletions(1);
        this.appendOutput("\n[shell exited]\n");
      }
    });
  }

  private appendOutput(text: string): void {
    if (!text) return;
    const chars = Array.from(text);
    this.outputPoints.push(...chars);
    if (this.outputPoints.length > MAX_BUFFER_CHARS) {
      const drop = this.outputPoints.length - Math.floor((MAX_BUFFER_CHARS * 3) / 4);
      this.outputPoints.splice(0, drop);
      this.outputBase += drop;
    }
  }

  private flushPendingCompletions(code: number): void {
    const waiters = this.pendingCompletions.splice(0);
    for (const resolve of waiters) resolve(code);
  }

  private consume(chunk: string): void {
    const combined = this.pendingLine + chunk.replace(/\r\n/g, "\n");
    const lines = combined.split("\n");
    this.pendingLine = lines.pop() ?? "";

    for (const line of lines) {
      let exitCode: number | null = null;
      const cleaned = line.replace(SENTINEL_REGEX, (_match, rawCode) => {
        exitCode = Number.parseInt(rawCode, 10);
        return "";
      });
      if (cleaned.length > 0 || exitCode === null) {
        this.appendOutput(`${cleaned}\n`);
      }
      if (exitCode !== null) {
        this.running = false;
        this.flushPendingCompletions(exitCode);
      }
    }

    if (this.pendingLine.includes(SENTINEL_PREFIX)) {
      let exitCode: number | null = null;
      const cleaned = this.pendingLine.replace(SENTINEL_REGEX, (_match, rawCode) => {
        exitCode = Number.parseInt(rawCode, 10);
        return "";
      });
      if (exitCode !== null) {
        if (cleaned) this.appendOutput(cleaned);
        this.pendingLine = "";
        this.running = false;
        this.flushPendingCompletions(exitCode);
      }
    }
  }

  run(command: string): Promise<number> {
    const trimmed = command.trim();
    if (!trimmed) return Promise.resolve(0);
    this.ensureStarted();
    this.appendOutput(`${this.outputPoints.length ? "\n" : ""}$ ${trimmed}\n`);
    this.history.push(trimmed);
    if (this.history.length > 200) this.history = this.history.slice(-200);
    this.running = true;

    const isWin = process.platform === "win32";
    const wrapped = isWin
      ? `${Buffer.from(trimmed, "utf8").toString("base64")}\n`
      : `${trimmed}\nprintf '${SENTINEL_PREFIX}%d__\\n' $?\n`;

    return new Promise<number>((resolve) => {
      this.pendingCompletions.push(resolve);
      try {
        this.child?.stdin.write(wrapped, "utf8");
      } catch {
        this.running = false;
        this.flushPendingCompletions(1);
      }
    });
  }

  /** Sends raw stdin to a currently running interactive command. */
  sendInput(line: string): void {
    if (!this.child) return;
    try {
      this.child.stdin.write(`${line}\n`, "utf8");
    } catch { /* ignore */ }
  }

  interrupt(): void {
    if (!this.child) {
      this.running = false;
      this.flushPendingCompletions(130);
      return;
    }
    // On Windows without ConPTY Ctrl-C events, cleanly recycle the shell tree so stuck commands stop immediately.
    const old = this.child;
    this.child = null;
    this.running = false;
    this.pendingLine = "";
    this.flushPendingCompletions(130);
    killTree(old, "SIGTERM");
    this.appendOutput("\n^C [interrupted — shell restarted]\n");
    this.ensureStarted();
  }

  clear(): void {
    this.outputPoints = [];
    this.outputBase = 0;
    this.epoch = randomUUID();
  }

  restart(): void {
    const old = this.child;
    this.child = null;
    this.running = false;
    this.pendingLine = "";
    this.flushPendingCompletions(1);
    if (old) killTree(old, "SIGTERM");
    this.clear();
    this.ensureStarted();
  }

  dispose(): void {
    const old = this.child;
    this.child = null;
    this.running = false;
    this.flushPendingCompletions(1);
    if (old) {
      try { old.stdin.end(); } catch { /* ignore */ }
      killTree(old, "SIGTERM");
    }
  }

  snapshot(query?: { from?: number; epoch?: string }): HostTerminalSnapshot {
    const totalEnd = this.outputBase + this.outputPoints.length;
    const requestedFrom = Number.isFinite(query?.from) ? Number(query?.from) : 0;
    const sameEpoch = Boolean(query?.epoch && query.epoch === this.epoch);
    const reset = !sameEpoch || requestedFrom < this.outputBase;
    const start = reset ? this.outputBase : Math.min(requestedFrom, totalEnd);
    const sliceOffset = Math.max(0, start - this.outputBase);
    const text = this.outputPoints.slice(sliceOffset).join("");
    return {
      epoch: this.epoch,
      start,
      end: totalEnd,
      text,
      reset,
      isRunning: this.running,
      agentCommandRunning: false,
      history: [...this.history],
      workdir: this.workdir,
    };
  }
}
