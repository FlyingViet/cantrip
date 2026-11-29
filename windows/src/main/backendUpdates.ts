// Keeps each backend's CLI on this PC current with its own `update` command, as Cantrip on the Mac does
// (BackendUpdater.swift): every 6 hours between 9 AM and 9 PM and on Update now, one CLI at a time and
// only while that backend has no run going. It reads `--version` before and after, then checks the CLI the
// way Settings › Backends does. A new version that fails its check is alerted and isn't tried on schedule
// for a day; unlike the Mac, Cantrip for Windows has no old version to go back to. Results are kept in
// userData beside the backend checks, and every attempt is in Cantrip.log (`backend-update:`).
import { mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import path from "node:path";
import { BACKEND_IDS, BACKEND_NAMES } from "../shared/backendHealth";
import type { BackendId, BackendUpdate, BackendUpdateOutcome } from "../shared/types";
import type { CommandSpec } from "./backends";
import {
  firstLine,
  parseVersion,
  VERSION_TIMEOUT_MS,
  type BackendProbe,
  type CommandResult,
  type RunOptions,
} from "./backendHealth";

export const UPDATE_INTERVAL_MS = 6 * 3_600_000;
export const UPDATE_TIMEOUT_MS = 15 * 60_000;
/** A version that failed its check isn't tried again on schedule for this long. */
export const SKIP_RETRY_MS = 24 * 3_600_000;
/** Scheduled updates run in the day (9 AM to 9 PM), when someone is around to notice a change. */
const ROUTINE_HOURS = { from: 9, until: 21 };
const TICK_MS = 60_000;
/** The first scheduled update waits this long after launch. */
const FIRST_SCHEDULE_MS = 10 * 60_000;
/** A failed check after an update is tried once more after this long (a slow network isn't a broken CLI). */
const RECHECK_DELAY_MS = 5_000;

/** Update now (`manual`) or the 6-hour schedule. */
type Trigger = "scheduled" | "manual";

export interface UpdateResult {
  outcome: BackendUpdateOutcome;
  from?: string;
  to?: string;
  at: string;
  message: string;
}

export interface UpdaterOptions {
  /** The JSON file in userData. */
  storePath: string;
  resolve(id: BackendId): Promise<CommandSpec | null>;
  run(spec: CommandSpec, args: string[], timeoutMs: number, options?: RunOptions): Promise<CommandResult>;
  /** Settings › Backends' check of `id`, run again after an update; what it found. */
  probe(id: BackendId): Promise<BackendProbe | undefined>;
  /** Whether the last check found it installed: only installed CLIs are updated on schedule. */
  installed(id: BackendId): boolean;
  /** Whether the last check found it signed in, so an update that loses the sign-in counts as broken. */
  signedIn(id: BackendId): boolean | undefined;
  /** The run that keeps it from updating now ("a Codex run"), or null. */
  busy(id: BackendId): string | null;
  notify(title: string, body: string): void;
  log?(line: string): void;
  onChange?(): void;
  now?(): number;
  recheckDelayMs?: number;
}

interface Saved {
  /** Settings › Keep the CLIs up to date (`backendAutoUpdate`). */
  backendAutoUpdate: boolean;
  /** When each CLI's last update finished. */
  checkedAt: Partial<Record<BackendId, string>>;
  results: Partial<Record<BackendId, UpdateResult>>;
  /** A version that failed its check: which, and when. */
  skipped: Partial<Record<BackendId, string>>;
  skippedAt: Partial<Record<BackendId, string>>;
}

function emptySaved(): Saved {
  return { backendAutoUpdate: true, checkedAt: {}, results: {}, skipped: {}, skippedAt: {} };
}

function sleep(milliseconds: number): Promise<void> {
  return new Promise((resolve) => setTimeout(resolve, milliseconds));
}

/** What an `update` run said, for the row and the log: its first line, or why it didn't finish. */
function said(result: CommandResult, timeoutMs: number): string {
  if (result.timedOut) return `it didn't finish within ${Math.round(timeoutMs / 60_000)} minutes`;
  if (result.error) return `it couldn't start (${result.error})`;
  return firstLine(`${result.stdout}\n${result.stderr}`) || (result.code === null ? "it was stopped" : `it exited with code ${result.code}`);
}

export class BackendUpdater {
  private saved: Saved = emptySaved();
  private readonly pending = new Map<BackendId, Trigger>();
  /** Why a pending update can't start yet ("a Codex run finishes"). */
  private readonly waiting = new Map<BackendId, string>();
  /** The one CLI updating now. */
  private active: BackendId | null = null;
  private interval: ReturnType<typeof setInterval> | undefined;
  private readonly now: () => number;

  constructor(private readonly options: UpdaterOptions) {
    this.now = options.now ?? Date.now;
    try {
      const loaded = JSON.parse(readFileSync(options.storePath, "utf8")) as Partial<Saved>;
      const saved = emptySaved();
      if (typeof loaded?.backendAutoUpdate === "boolean") saved.backendAutoUpdate = loaded.backendAutoUpdate;
      for (const key of ["checkedAt", "results", "skipped", "skippedAt"] as const) {
        const value = loaded?.[key];
        if (value && typeof value === "object" && !Array.isArray(value)) Object.assign(saved[key], value);
      }
      this.saved = saved;
    } catch {
      // First launch, or an unreadable file: start empty, with automatic updates on.
    }
  }

  /** Looks every minute; the first scheduled update comes 10 minutes after launch. */
  start(firstScheduleMs = FIRST_SCHEDULE_MS): void {
    const launched = this.now();
    clearInterval(this.interval);
    this.interval = setInterval(() => this.tick(this.now() - launched >= firstScheduleMs), TICK_MS);
    this.interval.unref?.();
  }

  stop(): void {
    clearInterval(this.interval);
    this.interval = undefined;
  }

  /** Seconds between automatic updates. */
  readonly updateInterval = UPDATE_INTERVAL_MS / 1000;

  get autoUpdate(): boolean {
    return this.saved.backendAutoUpdate;
  }

  /** Off: only Update now runs, and scheduled updates waiting to start are dropped. */
  setAutoUpdate(enabled: boolean): void {
    if (this.saved.backendAutoUpdate === enabled) return;
    this.saved.backendAutoUpdate = enabled;
    this.save();
    this.options.log?.(`backend-update: automatic updates ${enabled ? "on" : "off"}`);
    this.tick(false);
    this.options.onChange?.();
  }

  /** Asks for each CLI that's due (`scheduling`), and starts the ones waiting that now can. */
  tick(scheduling = true): void {
    const now = this.now();
    if (this.saved.backendAutoUpdate) {
      if (scheduling) {
        for (const id of BACKEND_IDS) {
          if (!this.pending.has(id) && this.active !== id && this.isDue(id, now)) this.pending.set(id, "scheduled");
        }
      }
    } else {
      for (const [id, trigger] of this.pending) {
        if (trigger !== "scheduled") continue;
        this.pending.delete(id);
        this.waiting.delete(id);
      }
    }
    this.next();
  }

  /** Update now. Returns what happens next ("Updating Codex…", "Codex updates once a Codex run finishes."). */
  request(id: BackendId): string {
    const name = BACKEND_NAMES[id];
    if (this.active === id) return `${name} is updating now.`;
    if (!this.options.installed(id)) return `${name} isn't installed on this PC.`;
    this.pending.set(id, "manual");
    this.next();
    if (this.active === id) return `Updating ${name}…`;
    return `${name} updates once ${this.waiting.get(id) ?? "it can"}.`;
  }

  /** What Settings › Backends shows for `id` (`BackendHealth.update`). */
  status(id: BackendId, installed: boolean): BackendUpdate {
    const result = this.saved.results[id];
    const update: BackendUpdate = { state: "idle", auto: this.saved.backendAutoUpdate, canUpdate: installed };
    if (result) Object.assign(update, { message: result.message, at: result.at, outcome: result.outcome });
    const reason = this.waiting.get(id);
    const trigger = this.pending.get(id);
    if (this.active === id) {
      Object.assign(update, { state: "updating", message: "Updating…", canUpdate: false });
      delete update.at;
    } else if (reason && trigger) {
      update.state = "waiting";
      update.message = trigger === "scheduled" ? `Next update check once ${reason}` : `Updates once ${reason}`;
      delete update.at;
    }
    return update;
  }

  private isDue(id: BackendId, now: number): boolean {
    if (!this.options.installed(id)) return false;
    const skippedAt = Date.parse(this.saved.skippedAt[id] ?? "");
    if (Number.isFinite(skippedAt) && now - skippedAt < SKIP_RETRY_MS) return false;
    const last = Date.parse(this.saved.checkedAt[id] ?? "");
    return !Number.isFinite(last) || now - last >= UPDATE_INTERVAL_MS;
  }

  /** Why `id`'s update can't start now, or null. Update now waits only for a run or another update. */
  private gate(id: BackendId, trigger: Trigger): string | null {
    const busy = this.options.busy(id);
    if (busy) return `${busy} finishes`;
    if (this.active) return `${BACKEND_NAMES[this.active]}'s update finishes`;
    if (trigger === "manual") return null;
    const hour = new Date(this.now()).getHours();
    return hour >= ROUTINE_HOURS.from && hour < ROUTINE_HOURS.until ? null : "it's between 9 AM and 9 PM";
  }

  /** Starts the first pending update that can (one at a time); the rest say what they wait for. */
  private next(): void {
    let changed = false;
    for (const id of BACKEND_IDS) {
      const trigger = this.pending.get(id);
      if (!trigger || this.active === id) continue;
      const reason = this.gate(id, trigger);
      if (reason) {
        if (this.waiting.get(id) !== reason) {
          this.waiting.set(id, reason);
          if (trigger === "manual") this.options.log?.(`backend-update: ${id}: waiting until ${reason}`);
          changed = true;
        }
        continue;
      }
      this.pending.delete(id);
      this.waiting.delete(id);
      this.active = id;
      changed = true;
      void this.run(id, trigger);
    }
    if (changed) this.options.onChange?.();
  }

  private async run(id: BackendId, trigger: Trigger): Promise<void> {
    const wasSignedIn = this.options.signedIn(id);
    let result: UpdateResult;
    try {
      result = await this.update(id, trigger, wasSignedIn);
    } catch (error) {
      const message = error instanceof Error ? error.message : String(error);
      this.options.log?.(`backend-update: ${id}: failed: ${message}`);
      result = { outcome: "failed", at: new Date(this.now()).toISOString(), message: `The update didn't finish: ${message}` };
    }
    this.finish(id, result);
  }

  private finish(id: BackendId, result: UpdateResult): void {
    const name = BACKEND_NAMES[id];
    this.active = null;
    this.saved.checkedAt[id] = result.at;
    this.saved.results[id] = result;
    const broken = result.message.includes("failed its check");
    if (broken) {
      // A version that failed its check (even one too broken to say its number) waits a day.
      this.saved.skipped[id] = result.to ?? "unknown";
      this.saved.skippedAt[id] = result.at;
    } else if (result.outcome === "updated") {
      delete this.saved.skipped[id];
      delete this.saved.skippedAt[id];
    }
    this.save();
    if (broken) this.options.notify(`${[name, result.to].filter(Boolean).join(" ")} failed its check`, result.message);
    this.options.onChange?.();
    this.next();
  }

  private async version(spec: CommandSpec): Promise<string | undefined> {
    const result = await this.options.run(spec, ["--version"], VERSION_TIMEOUT_MS);
    if (result.code !== 0 || result.timedOut || result.error) return undefined;
    return parseVersion(`${result.stdout}\n${result.stderr}`);
  }

  private async update(id: BackendId, trigger: Trigger, wasSignedIn: boolean | undefined): Promise<UpdateResult> {
    const name = BACKEND_NAMES[id];
    const at = () => new Date(this.now()).toISOString();
    const spec = await this.options.resolve(id).catch(() => null);
    if (!spec) {
      this.options.log?.(`backend-update: ${id}: not installed`);
      return { outcome: "failed", at: at(), message: `${name} isn't installed on this PC.` };
    }
    const before = await this.version(spec);
    this.options.log?.(
      `backend-update: ${id}: running \`${id} update\` (${before ?? "version unknown"}, ${trigger === "scheduled" ? "scheduled" : "asked for"})`,
    );
    // Never a shell (runCommand's execFile) and no stdin: an update that asks a question can't wait on it.
    const output = await this.options.run(spec, ["update"], UPDATE_TIMEOUT_MS, { closeStdin: true });
    const after = await this.version(spec);
    const outputLine = said(output, UPDATE_TIMEOUT_MS);
    if (after && after === before) {
      if (output.code !== 0 || output.timedOut || output.error) {
        this.options.log?.(`backend-update: ${id}: update failed at ${after}: ${outputLine}`);
        return { outcome: "failed", from: before, at: at(), message: `The update didn't finish: ${outputLine}` };
      }
      this.options.log?.(`backend-update: ${id}: up to date at ${after}`);
      return { outcome: "upToDate", from: after, to: after, at: at(), message: `Up to date at ${after}` };
    }
    const problem = after ? await this.check(id, wasSignedIn) : `it didn't answer --version after updating (${outputLine})`;
    if (!problem && after) {
      this.options.log?.(`backend-update: ${id}: updated ${before ?? "?"} -> ${after}; its check passed`);
      return { outcome: "updated", from: before, to: after, at: at(), message: before ? `Updated ${before} → ${after}` : `Updated to ${after}` };
    }
    const reason = problem ?? "its check failed";
    const fresh = after ?? "The new version";
    this.options.log?.(`backend-update: ${id}: ${fresh} failed its check (${reason}); skipping it for a day`);
    return {
      outcome: "failed",
      from: before,
      to: after,
      at: at(),
      message: `${fresh} failed its check: ${reason}. Try Update now or reinstall ${name}.`,
    };
  }

  /** Settings › Backends' check, once more after a few seconds if it fails. Null when it passes. */
  private async check(id: BackendId, wasSignedIn: boolean | undefined): Promise<string | null> {
    const once = async (): Promise<string | null> => {
      const probe = await this.options.probe(id).catch(() => undefined);
      if (!probe) return "its check didn't finish";
      if (!probe.installed) return "the CLI isn't found any more";
      if (wasSignedIn === true && probe.signedIn !== true) {
        return probe.signedIn === false ? "it's signed out" : `its sign-in check failed: ${probe.problem ?? "no answer"}`;
      }
      return null;
    };
    const first = await once();
    if (!first) return null;
    await sleep(this.options.recheckDelayMs ?? RECHECK_DELAY_MS);
    return (await once()) ? first : null;
  }

  private save(): void {
    try {
      mkdirSync(path.dirname(this.options.storePath), { recursive: true });
      const temporary = `${this.options.storePath}.tmp`;
      writeFileSync(temporary, JSON.stringify(this.saved), "utf8");
      renameSync(temporary, this.options.storePath);
    } catch {
      // Losing it only means an early update check, or a switched-off setting coming back on.
    }
  }
}
