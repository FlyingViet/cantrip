import { randomUUID } from "node:crypto";
import { createReadStream, existsSync, lstatSync, mkdirSync, readFileSync, realpathSync, renameSync, statSync, unlinkSync, writeFileSync } from "node:fs";
import type * as http from "node:http";
import { basename, dirname, extname, isAbsolute, join, relative, resolve, sep } from "node:path";
import { safeFileName } from "../download";
import type { BackendRunHandle, HostBackendRuntime } from "./backends";
import type { HostConfigStore } from "./hostConfig";
import type { AgentPolicyStore, CantripHookEngine } from "./policyAndHooks";

const APPLE_EPOCH_OFFSET = 978307200;
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const MAX_ARTIFACT_PREVIEW_BYTES = 20 * 1024 * 1024;
/** The result of a background run whose turn ended without a reply. */
const NO_REPLY = "The run ended with no reply.";
const MAX_PARALLEL_RUNS = 3;

function toAppleSeconds(unixSeconds: number): number {
  return unixSeconds - APPLE_EPOCH_OFFSET;
}

function nowApple(): number {
  return toAppleSeconds(Date.now() / 1000);
}

function canonicalPath(target: string): string {
  const abs = resolve(target);
  const trailing: string[] = [];
  let cursor = abs;
  while (!existsSync(cursor)) {
    const parent = dirname(cursor);
    if (parent === cursor) break;
    trailing.unshift(basename(cursor));
    cursor = parent;
  }
  const realBase = existsSync(cursor) ? realpathSync(cursor) : cursor;
  return trailing.length ? join(realBase, ...trailing) : realBase;
}

function isContained(candidate: string, root: string): boolean {
  try {
    const c = process.platform === "win32" ? canonicalPath(candidate).toLowerCase() : canonicalPath(candidate);
    const r = process.platform === "win32" ? canonicalPath(root).toLowerCase() : canonicalPath(root);
    return c === r || c.startsWith(r.endsWith(sep) ? r : r + sep);
  } catch {
    return false;
  }
}

export interface HostHomeSchedule {
  kind: "once" | "interval" | "weekdays" | "monthly" | string;
  intervalMinutes?: number;
  hour?: number;
  minute?: number;
  weekdays?: number[];
  dayOfMonth?: number;
  at?: number; // AppleReferenceSeconds
}

export interface HostHomeTaskRun {
  id: string;
  startedAt: number;
  finishedAt: number;
  status: string;
  summary: string;
  model?: string;
}

export interface HostHomeTask {
  id: string;
  title: string;
  prompt: string;
  schedule: HostHomeSchedule;
  hasSchedule?: boolean;
  enabled: boolean;
  createdAt: number;
  updatedAt: number;
  nextRunAt?: number;
  lastRunAt?: number;
  state: "scheduled" | "running" | "succeeded" | "failed" | "paused" | "ready";
  activeRunID?: string;
  runs: HostHomeTaskRun[];
}

export interface HostHomeArtifact {
  id: string;
  title: string;
  relativePath: string;
  kind: string;
  mimeType: string;
  size: number;
  createdAt: number;
}

export interface HostUpcomingEntry {
  id: string;
  kind: "scheduled" | "waiter";
  title: string;
  detail?: string;
  dueAt?: number; // UnixSeconds
  prompt?: string;
  source?: string;
  cancellable: boolean;
}

export interface HostBackgroundRun {
  id: string;
  kind: "task" | "incident";
  route: "hidden" | "tab";
  taskID?: string;
  title: string;
  prompt: string;
  status: "running" | "succeeded" | "failed" | "cancelled";
  activity: string;
  output: string;
  startedAt: number;
  finishedAt?: number;
}

interface PersistedHomeDoc {
  version: number;
  revision: string;
  tasks: HostHomeTask[];
  artifacts: HostHomeArtifact[];
  upcoming: HostUpcomingEntry[];
  views: Array<Record<string, unknown>>;
}

function guessMime(filePath: string): { mime: string; kind: string } {
  const ext = extname(filePath).toLowerCase();
  switch (ext) {
    case ".md": case ".markdown": return { mime: "text/markdown; charset=utf-8", kind: "markdown" };
    case ".txt": case ".log": return { mime: "text/plain; charset=utf-8", kind: "text" };
    case ".json": return { mime: "application/json; charset=utf-8", kind: "data" };
    case ".csv": return { mime: "text/csv; charset=utf-8", kind: "data" };
    case ".html": case ".htm": return { mime: "text/html; charset=utf-8", kind: "html" };
    case ".png": return { mime: "image/png", kind: "image" };
    case ".jpg": case ".jpeg": return { mime: "image/jpeg", kind: "image" };
    case ".webp": return { mime: "image/webp", kind: "image" };
    case ".pdf": return { mime: "application/pdf", kind: "pdf" };
    case ".mp4": return { mime: "video/mp4", kind: "video" };
    default: return { mime: "application/octet-stream", kind: "file" };
  }
}

export function computeNextRunAt(schedule: HostHomeSchedule, fromUnixSeconds: number): number | undefined {
  if (schedule.kind === "interval") {
    const mins = Math.max(1, Math.round(schedule.intervalMinutes ?? 60));
    return toAppleSeconds(fromUnixSeconds + mins * 60);
  }
  if (schedule.kind === "once") {
    if (typeof schedule.at === "number" && schedule.at > toAppleSeconds(fromUnixSeconds)) return schedule.at;
    return undefined;
  }
  if (schedule.kind === "weekdays") {
    const hour = Math.max(0, Math.min(23, Math.round(schedule.hour ?? 9)));
    const minute = Math.max(0, Math.min(59, Math.round(schedule.minute ?? 0)));
    const days = new Set(Array.isArray(schedule.weekdays) && schedule.weekdays.length ? schedule.weekdays : [1, 2, 3, 4, 5, 6, 7]);
    const base = new Date(fromUnixSeconds * 1000);
    for (let offset = 0; offset <= 8; offset++) {
      const candidate = new Date(base.getFullYear(), base.getMonth(), base.getDate() + offset, hour, minute, 0, 0);
      if (candidate.getTime() <= fromUnixSeconds * 1000) continue;
      // Swift Calendar weekday: 1=Sun .. 7=Sat
      const swiftDay = candidate.getDay() + 1;
      if (days.has(swiftDay)) return toAppleSeconds(candidate.getTime() / 1000);
    }
  }
  if (schedule.kind === "monthly") {
    const day = Math.max(1, Math.min(28, Math.round(schedule.dayOfMonth ?? 1)));
    const hour = Math.max(0, Math.min(23, Math.round(schedule.hour ?? 9)));
    const minute = Math.max(0, Math.min(59, Math.round(schedule.minute ?? 0)));
    const base = new Date(fromUnixSeconds * 1000);
    for (let mOff = 0; mOff <= 2; mOff++) {
      const candidate = new Date(base.getFullYear(), base.getMonth() + mOff, day, hour, minute, 0, 0);
      if (candidate.getTime() > fromUnixSeconds * 1000) return toAppleSeconds(candidate.getTime() / 1000);
    }
  }
  return undefined;
}

function writeAtomicJSON(filePath: string, payload: unknown): void {
  mkdirSync(dirname(filePath), { recursive: true, mode: 0o700 });
  const tmp = `${filePath}.tmp`;
  writeFileSync(tmp, JSON.stringify(payload, null, 2), { mode: 0o600 });
  renameSync(tmp, filePath);
}

/**
 * Windows Host Home Engine:
 * - Persistent Home Tasks (create/edit/pause/reorder/delete/run-now) + live 30s scheduler.
 * - Bounded parallel Background Runs (`maxParallel = 3`) executing through the host's backend runtime
 *   with AgentPolicyStore + CantripHookEngine enforcement.
 * - Upcoming scheduled items + cancellable one-shot items.
 * - Artifacts registry & symlink-contained streaming file downloads (`supportsDownloads: true`).
 * - Views list support (`home-views.json`).
 */
export class HostHomeEngine {
  readonly artifactsDir: string;
  private readonly storeFile: string;
  private doc: PersistedHomeDoc;
  private schedulerTimer: ReturnType<typeof setInterval> | null = null;
  private readonly activeHandles = new Map<string, BackendRunHandle>();
  private readonly runs: HostBackgroundRun[] = [];
  private readonly queuedRuns: Array<{ id: string; taskID?: string; title: string; prompt: string }> = [];

  constructor(
    private readonly dataDir: string,
    private readonly configStore: HostConfigStore,
    private readonly policyStore: AgentPolicyStore,
    private readonly hookEngine: CantripHookEngine,
    private readonly backendRuntime: HostBackendRuntime,
    private readonly bgSessionID: string,
  ) {
    this.storeFile = join(dataDir, "home-store.json");
    this.artifactsDir = join(dataDir, "artifacts");
    mkdirSync(this.artifactsDir, { recursive: true, mode: 0o700 });
    this.doc = this.load();
  }

  start(): void {
    if (this.schedulerTimer) return;
    this.schedulerTimer = setInterval(() => this.tickScheduler(), 30_000);
    this.schedulerTimer.unref();
  }

  stop(): void {
    if (this.schedulerTimer) {
      clearInterval(this.schedulerTimer);
      this.schedulerTimer = null;
    }
    for (const handle of this.activeHandles.values()) {
      try { handle.cancel(); } catch { /* ignore */ }
    }
    this.activeHandles.clear();
  }

  private load(): PersistedHomeDoc {
    if (existsSync(this.storeFile)) {
      try {
        const parsed = JSON.parse(readFileSync(this.storeFile, "utf8")) as Partial<PersistedHomeDoc>;
        return {
          version: 1,
          revision: typeof parsed.revision === "string" ? parsed.revision : randomUUID(),
          tasks: Array.isArray(parsed.tasks) ? parsed.tasks : [],
          artifacts: Array.isArray(parsed.artifacts) ? parsed.artifacts : [],
          upcoming: Array.isArray(parsed.upcoming) ? parsed.upcoming : [],
          views: Array.isArray(parsed.views) ? parsed.views : [],
        };
      } catch { /* fallback to fresh store */ }
    }
    return { version: 1, revision: randomUUID(), tasks: [], artifacts: [], upcoming: [], views: [] };
  }

  private save(): void {
    this.doc.revision = randomUUID();
    writeAtomicJSON(this.storeFile, this.doc);
  }

  // MARK: - Tasks CRUD & Reordering

  tasksSnapshot(ifChangedFrom?: string | null): Record<string, unknown> {
    if (ifChangedFrom && ifChangedFrom === this.doc.revision) {
      return { unchanged: true, revision: this.doc.revision };
    }
    return {
      tasks: this.doc.tasks,
      revision: this.doc.revision,
      supportsReordering: true,
      ...(this.doc.views.length > 0 ? { supportsViews: true } : {}),
    };
  }

  createTask(input: {
    title: string;
    prompt: string;
    schedule?: HostHomeSchedule;
    hasSchedule?: boolean;
    enabled?: boolean;
  }): { status: number; body: Record<string, unknown> } {
    const title = String(input.title ?? "").trim();
    const prompt = String(input.prompt ?? "").trim();
    if (!title || !prompt) return { status: 400, body: { error: "Provide both title and prompt." } };
    const hasSchedule = input.hasSchedule !== false && Boolean(input.schedule);
    const schedule: HostHomeSchedule = input.schedule ?? { kind: "interval", intervalMinutes: 60 };
    const enabled = input.enabled !== false;
    const now = nowApple();
    const nextRunAt = hasSchedule && enabled ? computeNextRunAt(schedule, Date.now() / 1000) : undefined;
    const task: HostHomeTask = {
      id: randomUUID().toUpperCase(),
      title: title.slice(0, 120),
      prompt,
      schedule,
      hasSchedule,
      enabled,
      createdAt: now,
      updatedAt: now,
      nextRunAt,
      state: !enabled ? "paused" : hasSchedule ? "scheduled" : "ready",
      runs: [],
    };
    this.doc.tasks.push(task);
    this.save();
    return { status: 201, body: { task, ...this.tasksSnapshot() } };
  }

  updateTask(
    id: string,
    patch: { title?: string; prompt?: string; schedule?: HostHomeSchedule; hasSchedule?: boolean; enabled?: boolean },
  ): { status: number; body: Record<string, unknown> } {
    if (!UUID_RE.test(id)) return { status: 400, body: { error: "Invalid task ID." } };
    const task = this.doc.tasks.find((t) => t.id.toUpperCase() === id.toUpperCase());
    if (!task) return { status: 404, body: { error: "Task not found." } };
    if (typeof patch.title === "string" && patch.title.trim()) task.title = patch.title.trim().slice(0, 120);
    if (typeof patch.prompt === "string" && patch.prompt.trim()) task.prompt = patch.prompt.trim();
    if (patch.schedule) task.schedule = patch.schedule;
    if (typeof patch.hasSchedule === "boolean") task.hasSchedule = patch.hasSchedule;
    if (typeof patch.enabled === "boolean") task.enabled = patch.enabled;
    task.updatedAt = nowApple();
    if (task.state !== "running") {
      task.nextRunAt = task.enabled && task.hasSchedule !== false ? computeNextRunAt(task.schedule, Date.now() / 1000) : undefined;
      task.state = !task.enabled ? "paused" : task.hasSchedule !== false ? "scheduled" : "ready";
    }
    this.save();
    return { status: 200, body: { task, ...this.tasksSnapshot() } };
  }

  deleteTask(id: string): { status: number; body: Record<string, unknown> } {
    if (!UUID_RE.test(id)) return { status: 400, body: { error: "Invalid task ID." } };
    const before = this.doc.tasks.length;
    this.doc.tasks = this.doc.tasks.filter((t) => t.id.toUpperCase() !== id.toUpperCase());
    if (this.doc.tasks.length === before) return { status: 404, body: { error: "Task not found." } };
    this.save();
    return { status: 200, body: this.tasksSnapshot() };
  }

  moveTask(id: string, targetID: string, placement: "before" | "after"): { status: number; body: Record<string, unknown> } {
    const idx = this.doc.tasks.findIndex((t) => t.id.toUpperCase() === id.toUpperCase());
    const targetIdx = this.doc.tasks.findIndex((t) => t.id.toUpperCase() === targetID.toUpperCase());
    if (idx < 0 || targetIdx < 0) return { status: 404, body: { error: "Task not found." } };
    if (idx !== targetIdx) {
      const [moved] = this.doc.tasks.splice(idx, 1);
      const nextTarget = this.doc.tasks.findIndex((t) => t.id.toUpperCase() === targetID.toUpperCase());
      this.doc.tasks.splice(placement === "after" ? nextTarget + 1 : nextTarget, 0, moved);
      this.save();
    }
    return { status: 200, body: this.tasksSnapshot() };
  }

  // MARK: - Scheduler & Background Execution

  tickScheduler(nowMs = Date.now()): void {
    const nowApp = toAppleSeconds(nowMs / 1000);
    for (const task of this.doc.tasks) {
      if (!task.enabled || task.hasSchedule === false || task.state === "running") continue;
      if (typeof task.nextRunAt === "number" && task.nextRunAt <= nowApp) {
        this.enqueueBackgroundRun({ taskID: task.id, title: task.title, prompt: task.prompt });
        task.nextRunAt = computeNextRunAt(task.schedule, nowMs / 1000);
        if (task.schedule.kind === "once") task.enabled = false;
        this.save();
      }
    }
    // Fire due one-shot upcoming items
    const due = this.doc.upcoming.filter((u) => u.kind === "scheduled" && typeof u.dueAt === "number" && u.dueAt <= nowMs / 1000);
    if (due.length) {
      this.doc.upcoming = this.doc.upcoming.filter((u) => !due.includes(u));
      for (const item of due) {
        if (item.prompt) this.enqueueBackgroundRun({ title: item.title, prompt: item.prompt });
      }
      this.save();
    }
  }

  runTaskNow(id: string): { status: number; body: Record<string, unknown> } {
    if (!UUID_RE.test(id)) return { status: 400, body: { error: "Invalid task ID." } };
    const task = this.doc.tasks.find((t) => t.id.toUpperCase() === id.toUpperCase());
    if (!task) return { status: 404, body: { error: "Task not found." } };
    if (task.state === "running") return { status: 409, body: { error: "Task is already running." } };
    const run = this.enqueueBackgroundRun({ taskID: task.id, title: task.title, prompt: task.prompt });
    return { status: 202, body: { runID: run.id, ...this.tasksSnapshot() } };
  }

  private enqueueBackgroundRun(spec: { taskID?: string; title: string; prompt: string }): { id: string } {
    const id = randomUUID().toUpperCase();
    if (this.activeHandles.size >= MAX_PARALLEL_RUNS) {
      this.queuedRuns.push({ id, ...spec });
      return { id };
    }
    this.startBackgroundRun({ id, ...spec });
    return { id };
  }

  private startBackgroundRun(spec: { id: string; taskID?: string; title: string; prompt: string }): void {
    const startedAt = nowApple();
    const run: HostBackgroundRun = {
      id: spec.id,
      kind: "task",
      route: "hidden",
      taskID: spec.taskID,
      title: spec.title,
      prompt: spec.prompt,
      status: "running",
      activity: "Starting…",
      output: "",
      startedAt,
    };
    this.runs.unshift(run);
    if (this.runs.length > 40) this.runs.length = 40;

    const task = spec.taskID ? this.doc.tasks.find((t) => t.id === spec.taskID) : undefined;
    if (task) {
      task.state = "running";
      task.activeRunID = run.id;
      this.save();
    }

    const cfg = this.configStore.current;
    const workdir = cfg.defaultWorkdir;
    // Unattended background tasks never auto-approve mutating actions via allowActions;
    // only read-only tools and explicitly allowed AgentPolicyStore rules run unattended.
    const policyCtx = { tabID: this.bgSessionID, workdir, backend: cfg.backend, tabKind: "home" as const, allowActions: false };
    const defaultSel = cfg.backend === "Claude Code"
      ? { model: cfg.claudeModel, effort: cfg.claudeEffort, contextTier: "" }
      : cfg.backend === "Copilot"
        ? { model: cfg.copilotModel, effort: cfg.copilotEffort, contextTier: cfg.copilotContextTier }
        : cfg.backend === "Codex"
          ? { model: cfg.codexModel, effort: cfg.codexEffort, contextTier: "" }
          : cfg.backend === "Antigravity"
            ? { model: cfg.agyModel, effort: cfg.agyEffort, contextTier: "" }
            : { model: cfg.localModel, effort: "", contextTier: "" };

    const handle = this.backendRuntime.run(
      {
        tabID: this.bgSessionID,
        backend: cfg.backend,
        prompt: spec.prompt,
        workdir,
        model: defaultSel.model,
        effort: defaultSel.effort,
        contextTier: defaultSel.contextTier,
        allowActions: false,
        previousTurns: [],
        config: cfg,
        localAPIKey: this.configStore.apiKey,
        hostDataDir: this.dataDir,
        checkTool: async (action) => {
          const outcome = await this.hookEngine.evaluatePreToolUse(action, policyCtx, this.policyStore);
          if (outcome.kind === "allow") return { allow: true, decidedBy: outcome.by };
          // Background runs cannot interactively prompt unless explicitly allowed by policy.
          return {
            allow: false,
            reason: outcome.kind === "deny" ? outcome.reason : "Background task action requires interactive approval.",
            decidedBy: outcome.kind === "deny" ? outcome.by : "Background policy",
          };
        },
      },
      (event) => {
        if (event.type === "status") run.activity = event.text;
        else if (event.type === "textDelta") run.output += event.text;
        else if (event.type === "done" || event.type === "failure") {
          this.activeHandles.delete(run.id);
          // The reply is the run's whole result: a turn that finished without one is a failure.
          const problem = event.type === "failure" ? event.message : run.output.trim() ? null : NO_REPLY;
          run.status = problem === null ? "succeeded" : "failed";
          run.activity = problem ?? "Finished";
          run.finishedAt = nowApple();
          if (problem !== null && !run.output.trim()) run.output = problem;
          if (task) {
            task.lastRunAt = run.finishedAt;
            task.activeRunID = undefined;
            task.state = run.status === "succeeded" ? (task.enabled && task.hasSchedule !== false ? "scheduled" : "succeeded") : "failed";
            task.runs.unshift({
              id: run.id,
              startedAt: run.startedAt,
              finishedAt: run.finishedAt,
              status: run.status,
              summary: (run.output || run.activity).trim().slice(0, 400),
            });
            if (task.runs.length > 20) task.runs.length = 20;
            this.save();
          }
          const next = this.queuedRuns.shift();
          if (next) this.startBackgroundRun(next);
        }
      },
    );
    this.activeHandles.set(run.id, handle);
  }

  stopBackgroundRun(runID: string): { status: number; body: Record<string, unknown> } {
    const handle = this.activeHandles.get(runID);
    const run = this.runs.find((r) => r.id.toUpperCase() === runID.toUpperCase());
    if (!handle && !run) return { status: 404, body: { error: "Background run not found." } };
    if (handle) {
      this.activeHandles.delete(runID);
      try { handle.cancel(); } catch { /* ignore */ }
    }
    if (run && run.status === "running") {
      run.status = "cancelled";
      run.activity = "Stopped";
      run.finishedAt = nowApple();
      const task = run.taskID ? this.doc.tasks.find((t) => t.id === run.taskID) : undefined;
      if (task) {
        task.activeRunID = undefined;
        task.state = task.enabled ? "scheduled" : "paused";
        this.save();
      }
    }
    return { status: 200, body: this.backgroundSnapshot() };
  }

  backgroundSnapshot(): Record<string, unknown> {
    return {
      sessionID: this.bgSessionID,
      runs: this.runs,
      queued: this.queuedRuns,
      revision: this.doc.revision,
      maxParallel: MAX_PARALLEL_RUNS,
      runningCount: this.activeHandles.size,
      supportsStop: true,
    };
  }

  // MARK: - Upcoming

  upcomingSnapshot(ifChangedFrom?: string | null): Record<string, unknown> {
    if (ifChangedFrom && ifChangedFrom === this.doc.revision) {
      return { unchanged: true, revision: this.doc.revision };
    }
    const items: Array<Record<string, unknown>> = [];
    for (const u of this.doc.upcoming) {
      items.push({
        id: u.id,
        kind: u.kind,
        title: u.title,
        detail: u.detail ?? "",
        nextRunAt: u.dueAt,
        schedule: u.kind === "waiter" ? "Waiter" : "Once",
        owner: u.source ?? "Scheduled",
        state: "scheduled",
        group: u.kind === "waiter" ? "waiting" : "next",
        cancelLabel: u.cancellable ? "Cancel" : undefined,
        canResume: false,
      });
    }
    for (const t of this.doc.tasks) {
      if (t.hasSchedule === false) continue;
      const nextUnix = typeof t.nextRunAt === "number" ? t.nextRunAt + APPLE_EPOCH_OFFSET : undefined;
      const schedLabel = t.schedule.kind === "interval"
        ? `Every ${t.schedule.intervalMinutes ?? 60} min`
        : t.schedule.kind === "weekdays"
          ? "Scheduled daily"
          : t.schedule.kind === "monthly"
            ? "Monthly"
            : "Once";
      items.push({
        id: `task:${t.id}`,
        kind: "task",
        title: t.title,
        detail: t.enabled ? "Scheduled Home task" : "Paused Home task",
        ...(nextUnix !== undefined ? { nextRunAt: nextUnix } : {}),
        schedule: schedLabel,
        owner: "Home Task",
        state: t.enabled ? "scheduled" : "paused",
        group: !t.enabled ? "paused" : t.schedule.kind === "once" ? "next" : "repeating",
        cancelLabel: t.enabled ? "Pause" : undefined,
        canResume: !t.enabled,
      });
    }
    items.sort((a, b) => Number(a.nextRunAt ?? Number.MAX_SAFE_INTEGER) - Number(b.nextRunAt ?? Number.MAX_SAFE_INTEGER));
    return { items, revision: this.doc.revision };
  }

  addUpcoming(input: { title: string; prompt?: string; dueAt: number; detail?: string }): { status: number; body: Record<string, unknown> } {
    const title = String(input.title ?? "").trim();
    if (!title || !Number.isFinite(input.dueAt)) return { status: 400, body: { error: "Provide title and dueAt (Unix seconds)." } };
    this.doc.upcoming.push({
      id: randomUUID().toUpperCase(),
      kind: "scheduled",
      title: title.slice(0, 140),
      detail: input.detail?.trim(),
      prompt: input.prompt?.trim(),
      dueAt: input.dueAt,
      cancellable: true,
    });
    this.save();
    return { status: 201, body: this.upcomingSnapshot() };
  }

  cancelUpcoming(id: string): { status: number; body: Record<string, unknown> } {
    if (id.startsWith("task:")) {
      const taskID = id.slice(5);
      const updated = this.updateTask(taskID, { enabled: false });
      if (updated.status !== 200) return updated;
      return { status: 200, body: { ...this.upcomingSnapshot(), message: "Paused scheduled task." } };
    }
    const before = this.doc.upcoming.length;
    this.doc.upcoming = this.doc.upcoming.filter((u) => u.id.toUpperCase() !== id.toUpperCase());
    if (this.doc.upcoming.length === before) return { status: 404, body: { error: "Upcoming item not found." } };
    this.save();
    return { status: 200, body: { ...this.upcomingSnapshot(), message: "Cancelled upcoming item." } };
  }

  resumeUpcoming(id: string): { status: number; body: Record<string, unknown> } {
    if (id.startsWith("task:")) {
      const taskID = id.slice(5);
      const updated = this.updateTask(taskID, { enabled: true });
      if (updated.status !== 200) return updated;
      return { status: 200, body: { ...this.upcomingSnapshot(), message: "Resumed scheduled task." } };
    }
    return { status: 400, body: { error: "Only paused scheduled tasks can be resumed." } };
  }

  // MARK: - Artifacts (Containment-checked previews & streaming downloads)

  artifactsSnapshot(ifChangedFrom?: string | null): Record<string, unknown> {
    if (ifChangedFrom && ifChangedFrom === this.doc.revision) {
      return { unchanged: true, revision: this.doc.revision };
    }
    return {
      artifacts: this.doc.artifacts,
      revision: this.doc.revision,
      supportsDownloads: true,
    };
  }

  registerArtifact(input: { title?: string; relativePath: string; contentBase64?: string }): { status: number; body: Record<string, unknown> } {
    const rawRel = String(input.relativePath ?? "").trim().replace(/\\/g, "/");
    if (!rawRel || isAbsolute(rawRel) || rawRel.includes("..")) {
      return { status: 400, body: { error: "relativePath must be a safe path inside the artifacts folder." } };
    }
    const cleanRel = rawRel.split("/").map((seg) => safeFileName(seg, "file")).join("/");
    const dest = resolve(this.artifactsDir, cleanRel);
    // Validate BOTH target path containment AND non-symlink before creating dirs or writing bytes.
    if (!isContained(dest, this.artifactsDir) || (existsSync(dest) && lstatSync(dest).isSymbolicLink())) {
      return { status: 400, body: { error: "Artifact path escapes the artifacts folder or targets a symlink." } };
    }
    if (typeof input.contentBase64 === "string") {
      if (input.contentBase64.length > Math.ceil((MAX_ARTIFACT_PREVIEW_BYTES * 4) / 3) + 8) {
        return { status: 413, body: { error: "Artifact exceeds 20 MiB." } };
      }
      const buf = Buffer.from(input.contentBase64, "base64");
      if (buf.length > MAX_ARTIFACT_PREVIEW_BYTES) return { status: 413, body: { error: "Artifact exceeds 20 MiB." } };
      mkdirSync(dirname(dest), { recursive: true, mode: 0o700 });
      if (!isContained(dest, this.artifactsDir) || (existsSync(dest) && lstatSync(dest).isSymbolicLink())) {
        return { status: 400, body: { error: "Artifact path escapes the artifacts folder." } };
      }
      writeFileSync(dest, buf, { mode: 0o600 });
    }
    if (!existsSync(dest) || lstatSync(dest).isSymbolicLink() || !isContained(dest, this.artifactsDir)) {
      return { status: 404, body: { error: "Artifact file not found inside artifacts folder." } };
    }
    const st = statSync(dest);
    if (!st.isFile()) return { status: 400, body: { error: "Artifact must be a regular file." } };
    const { mime, kind } = guessMime(dest);
    const artifact: HostHomeArtifact = {
      id: randomUUID().toUpperCase(),
      title: String(input.title ?? "").trim() || basename(dest),
      relativePath: relative(this.artifactsDir, dest).replace(/\\/g, "/"),
      kind,
      mimeType: mime,
      size: st.size,
      createdAt: toAppleSeconds(st.mtimeMs / 1000),
    };
    this.doc.artifacts.unshift(artifact);
    this.save();
    return { status: 201, body: { artifact, ...this.artifactsSnapshot() } };
  }

  resolveArtifactFile(id: string): { artifact: HostHomeArtifact; filePath: string } | null {
    if (!UUID_RE.test(id)) return null;
    const artifact = this.doc.artifacts.find((a) => a.id.toUpperCase() === id.toUpperCase());
    if (!artifact) return null;
    const full = resolve(this.artifactsDir, artifact.relativePath);
    if (!existsSync(full) || lstatSync(full).isSymbolicLink() || !isContained(full, this.artifactsDir)) return null;
    const st = statSync(full);
    if (!st.isFile()) return null;
    return { artifact, filePath: full };
  }

  readArtifactPreview(id: string): { status: number; body: Record<string, unknown> } {
    const found = this.resolveArtifactFile(id);
    if (!found) return { status: 404, body: { error: "Artifact not found." } };
    const st = statSync(found.filePath);
    if (st.size > MAX_ARTIFACT_PREVIEW_BYTES) return { status: 413, body: { error: "Artifact is larger than 20 MiB; download the file directly." } };
    const data = readFileSync(found.filePath).toString("base64");
    return {
      status: 200,
      body: {
        artifact: { id: found.artifact.id, title: found.artifact.title, mimeType: found.artifact.mimeType },
        data,
      },
    };
  }

  streamArtifactFile(id: string, res: http.ServerResponse): boolean {
    const found = this.resolveArtifactFile(id);
    if (!found) return false;
    const st = statSync(found.filePath);
    const downloadName = safeFileName(basename(found.filePath), "artifact");
    res.writeHead(200, {
      "content-type": found.artifact.mimeType,
      "content-length": String(st.size),
      "content-disposition": `attachment; filename="${downloadName}"`,
      "cache-control": "no-store",
      "x-content-type-options": "nosniff",
    });
    createReadStream(found.filePath).pipe(res);
    return true;
  }

  readArtifactThumbnail(id: string): { status: number; body: Record<string, unknown> } {
    const found = this.resolveArtifactFile(id);
    if (!found || !found.artifact.mimeType.startsWith("image/")) {
      return { status: 404, body: { error: "Thumbnail unavailable." } };
    }
    const st = statSync(found.filePath);
    if (st.size > 5 * 1024 * 1024) return { status: 413, body: { error: "Image too large for thumbnail." } };
    return {
      status: 200,
      body: { data: readFileSync(found.filePath).toString("base64"), mimeType: found.artifact.mimeType },
    };
  }

  deleteArtifact(id: string): { status: number; body: Record<string, unknown> } {
    const found = this.resolveArtifactFile(id);
    if (!found) return { status: 404, body: { error: "Artifact not found." } };
    try { unlinkSync(found.filePath); } catch { /* ignore */ }
    this.doc.artifacts = this.doc.artifacts.filter((a) => a.id.toUpperCase() !== id.toUpperCase());
    this.save();
    return { status: 200, body: { deleted: true, ...this.artifactsSnapshot() } };
  }

  // MARK: - Views

  viewsSnapshot(ifChangedFrom?: string | null): Record<string, unknown> {
    if (ifChangedFrom && ifChangedFrom === this.doc.revision) {
      return { unchanged: true, revision: this.doc.revision };
    }
    return { views: this.doc.views, revision: this.doc.revision };
  }
}
