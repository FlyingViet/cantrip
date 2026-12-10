import { randomUUID } from "node:crypto";
import { existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { freemem, totalmem } from "node:os";
import { dirname, join } from "node:path";

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const SENSITIVE_DECISION_RE = /\b(spend|purchase|buy|pay|book|flight|hotel|delete|destroy|drop\s+table|prod(uction)?|deploy|email|send\s+message|sms|post\s+public|publish|release|merge|push|transfer|wire|charge|billing|secret|token|password|keychain|credential|uninstall|format|revoke|disable)\b/i;

export interface HostGoalBudget {
  maxIterations: number;
  maxWallMinutes: number;
  maxConsecutiveSameError: number;
}

export interface HostGoalPredicateResult {
  predicateID: string;
  passed: boolean;
  summary: string;
  observedValue?: string | null;
  errorFingerprint?: string | null;
  checkedAt: number;
}

export interface HostGoalMilestone {
  id: string;
  title: string;
  summary: string;
  dependsOn: string[];
  status: string;
  requiredLeases: string[];
  activeLeaseIDs: string[];
  waitingReason?: string | null;
  iterations: number;
  consecutiveSameErrorCount: number;
  lastErrorFingerprint?: string | null;
  lastErrorSummary?: string | null;
  lastPredicateResults?: HostGoalPredicateResult[] | null;
  preMergeGateID?: string | null;
  telemetrySnapshotRef?: string | null;
  decisionItemID?: string | null;
}

export interface HostTelemetryCollector {
  id: string;
  label: string;
  unit?: string | null;
  direction: "higherIsBetter" | "lowerIsBetter" | string;
  tolerancePercent: number;
  onRegression: "tripMilestone" | "warnOnly" | "triggerDiagnostic" | string;
  fieldPath?: string | null;
  baselineValue?: number | null;
}

export interface HostTelemetrySample {
  collectorID: string;
  label: string;
  unit?: string | null;
  direction: string;
  value: number;
  baselineValue?: number | null;
  previousValue?: number | null;
  deltaPercent?: number | null;
  regressed: boolean;
  reason?: string | null;
}

export interface HostTelemetrySnapshot {
  id: string;
  milestoneID?: string | null;
  commitSHA?: string | null;
  capturedAt: number;
  samples: HostTelemetrySample[];
  hasRegression: boolean;
  summary: string;
}

export interface HostDecisionOption {
  id: string;
  label: string;
  detail?: string | null;
  recommended?: boolean | null;
}

export interface HostGoalDecision {
  id: string;
  goalID: string;
  goalTitle: string;
  milestoneID: string;
  title: string;
  contextSummary: string;
  options: HostDecisionOption[];
  recommendedOptionID?: string | null;
  riskLevel: "low" | "medium" | "high" | string;
  allowTimeoutDefault: boolean;
  timeoutMinutes?: number | null;
  expiresAt?: number | null;
  status: "pending" | "resolved" | "expired" | "cancelled" | string;
  selectedOptionID?: string | null;
  selectedBy?: string | null;
  createdAt: number;
  resolvedAt?: number | null;
}

export interface HostGoal {
  id: string;
  schemaVersion: number;
  title: string;
  summary: string;
  status: "active" | "paused" | "blocked" | "completed" | "failed" | "cancelled" | string;
  milestones: HostGoalMilestone[];
  budget: HostGoalBudget;
  iterations: number;
  consecutiveSameErrorCount: number;
  passedCount: number;
  totalMilestones: number;
  lastErrorFingerprint?: string | null;
  tripReason?: string | null;
  tripDetail?: string | null;
  createdAt: number;
  updatedAt: number;
  startedAt?: number | null;
  finishedAt?: number | null;
  preMergePolicyRef?: string | null;
  telemetryBaselineRef?: string | null;
  pendingDecisionIDs: string[];
  telemetryCollectors: HostTelemetryCollector[];
  telemetrySnapshots: HostTelemetrySnapshot[];
  decisions: HostGoalDecision[];
}

export interface HostResourceDefinition {
  name: string;
  capacity: number;
  defaultTTLSeconds: number;
  requiresMemoryAdmission: boolean;
  minFreeMemoryGB: number;
}

export interface HostResourceLease {
  id: string;
  resource: string;
  ownerLabel: string;
  ownerTabID?: string | null;
  ownerGoalID?: string | null;
  ownerMilestoneID?: string | null;
  ownerPID?: number | null;
  acquiredAt: number;
  expiresAt: number;
  ttlSeconds: number;
}

export interface HostResourceMemoryStatus {
  pressureLevel: "normal" | "warn" | "critical";
  availableGB: number;
  minFreeGB: number;
  admitsBuildSlot: boolean;
}

interface PersistedGoalsDoc {
  version: number;
  revision: string;
  goals: HostGoal[];
  decisions: HostGoalDecision[];
}

interface PersistedLeasesDoc {
  version: number;
  revision: string;
  definitions: HostResourceDefinition[];
  leases: HostResourceLease[];
}

const DEFAULT_DEFINITIONS: HostResourceDefinition[] = [
  {
    name: "build-slot",
    capacity: 1,
    defaultTTLSeconds: 1800,
    requiresMemoryAdmission: true,
    minFreeMemoryGB: 4,
  },
];

function nowUnix(): number {
  return Date.now() / 1000;
}

function isPIDAlive(pid: number): boolean {
  if (!Number.isInteger(pid) || pid <= 0) return false;
  try {
    process.kill(pid, 0);
    return true;
  } catch (err) {
    return (err as NodeJS.ErrnoException)?.code === "EPERM";
  }
}

/** Kahn topological cycle detector over milestone dependencies. */
export function validateMilestoneDAG(milestones: ReadonlyArray<{ id: string; dependsOn: string[] }>): string | null {
  const ids = new Set<string>();
  for (const ms of milestones) {
    if (!ms.id.trim()) return "Every milestone needs an id.";
    if (ids.has(ms.id)) return `Duplicate milestone id '${ms.id}'.`;
    ids.add(ms.id);
  }
  const inDegree = new Map<string, number>();
  const adj = new Map<string, string[]>();
  for (const ms of milestones) {
    inDegree.set(ms.id, 0);
    adj.set(ms.id, []);
  }
  for (const ms of milestones) {
    for (const dep of ms.dependsOn) {
      if (!ids.has(dep)) return `Milestone '${ms.id}' depends on unknown milestone '${dep}'.`;
      if (dep === ms.id) return `Milestone '${ms.id}' cannot depend on itself.`;
      adj.get(dep)!.push(ms.id);
      inDegree.set(ms.id, (inDegree.get(ms.id) ?? 0) + 1);
    }
  }
  const queue: string[] = [];
  for (const [id, deg] of inDegree) if (deg === 0) queue.push(id);
  let visited = 0;
  while (queue.length) {
    const cur = queue.shift()!;
    visited += 1;
    for (const next of adj.get(cur) ?? []) {
      const rem = (inDegree.get(next) ?? 1) - 1;
      inDegree.set(next, rem);
      if (rem === 0) queue.push(next);
    }
  }
  if (visited !== milestones.length) return "Milestone dependencies contain a cycle.";
  return null;
}

function writeAtomicJSON(filePath: string, payload: unknown): void {
  mkdirSync(dirname(filePath), { recursive: true, mode: 0o700 });
  const tmp = `${filePath}.tmp`;
  writeFileSync(tmp, JSON.stringify(payload, null, 2), { mode: 0o600 });
  renameSync(tmp, filePath);
}

/**
 * Windows Host Goal-Driven Autonomy Engine (Phase 1 & Phase 2 parity):
 * - Durable `goals.json` with Kahn DAG validation, circuit breakers, KPI telemetry regression checks,
 *   and non-blocking Decision Queue with strict low-risk-only auto-default enforcement.
 * - Durable `leases.json` with TTL expiration, owner PID liveness reclamation, and live OS RAM
 *   admission checks for `build-slot`.
 */
export class HostAutonomyEngine {
  private readonly goalsFile: string;
  private readonly leasesFile: string;
  private goalsDoc: PersistedGoalsDoc;
  private leasesDoc: PersistedLeasesDoc;
  private sweepTimer: ReturnType<typeof setInterval> | null = null;

  constructor(
    dataDir: string,
    private readonly memoryProvider: () => { freeBytes: number; totalBytes: number } = () => ({
      freeBytes: freemem(),
      totalBytes: totalmem(),
    }),
  ) {
    this.goalsFile = join(dataDir, "goals.json");
    this.leasesFile = join(dataDir, "leases.json");
    this.goalsDoc = this.loadGoals();
    this.leasesDoc = this.loadLeases();
    this.reclaimStaleLeases();
  }

  start(): void {
    if (this.sweepTimer) return;
    this.sweepTimer = setInterval(() => {
      this.sweepTimers();
    }, 30_000);
    this.sweepTimer.unref();
  }

  stop(): void {
    if (this.sweepTimer) {
      clearInterval(this.sweepTimer);
      this.sweepTimer = null;
    }
  }

  private loadGoals(): PersistedGoalsDoc {
    if (existsSync(this.goalsFile)) {
      try {
        const parsed = JSON.parse(readFileSync(this.goalsFile, "utf8")) as Partial<PersistedGoalsDoc>;
        if (Array.isArray(parsed.goals)) {
          return {
            version: 2,
            revision: typeof parsed.revision === "string" ? parsed.revision : randomUUID(),
            goals: parsed.goals,
            decisions: Array.isArray(parsed.decisions) ? parsed.decisions : [],
          };
        }
      } catch { /* start clean if corrupted */ }
    }
    return { version: 2, revision: randomUUID(), goals: [], decisions: [] };
  }

  private loadLeases(): PersistedLeasesDoc {
    if (existsSync(this.leasesFile)) {
      try {
        const parsed = JSON.parse(readFileSync(this.leasesFile, "utf8")) as Partial<PersistedLeasesDoc>;
        if (Array.isArray(parsed.leases)) {
          const defs = Array.isArray(parsed.definitions) && parsed.definitions.length
            ? parsed.definitions
            : DEFAULT_DEFINITIONS.map((d) => ({ ...d }));
          return {
            version: 1,
            revision: typeof parsed.revision === "string" ? parsed.revision : randomUUID(),
            definitions: defs,
            leases: parsed.leases,
          };
        }
      } catch { /* start clean if corrupted */ }
    }
    return {
      version: 1,
      revision: randomUUID(),
      definitions: DEFAULT_DEFINITIONS.map((d) => ({ ...d })),
      leases: [],
    };
  }

  private saveGoals(): void {
    this.goalsDoc.revision = randomUUID();
    writeAtomicJSON(this.goalsFile, this.goalsDoc);
  }

  private saveLeases(): void {
    this.leasesDoc.revision = randomUUID();
    writeAtomicJSON(this.leasesFile, this.leasesDoc);
  }

  private recomputeGoal(goal: HostGoal): void {
    goal.totalMilestones = goal.milestones.length;
    goal.passedCount = goal.milestones.filter((m) => m.status === "passed").length;
    const goalDecisions = this.goalsDoc.decisions.filter((d) => d.goalID === goal.id);
    goal.decisions = goalDecisions;
    goal.pendingDecisionIDs = goalDecisions.filter((d) => d.status === "pending").map((d) => d.id);
    if (goal.totalMilestones > 0 && goal.passedCount === goal.totalMilestones && goal.status === "active") {
      goal.status = "completed";
      goal.finishedAt = nowUnix();
    }
    goal.updatedAt = nowUnix();
  }

  // MARK: - Memory Pressure & Resource Leases

  memoryStatus(minFreeGB = 4): HostResourceMemoryStatus {
    const { freeBytes, totalBytes } = this.memoryProvider();
    const availableGB = Math.max(0, freeBytes / (1024 ** 3));
    const totalGB = Math.max(1, totalBytes / (1024 ** 3));
    const freeRatio = availableGB / totalGB;
    let pressureLevel: "normal" | "warn" | "critical" = "normal";
    if (availableGB < Math.min(2, minFreeGB * 0.5) || freeRatio < 0.08) {
      pressureLevel = "critical";
    } else if (availableGB < minFreeGB || freeRatio < 0.16) {
      pressureLevel = "warn";
    }
    return {
      pressureLevel,
      availableGB: Number(availableGB.toFixed(2)),
      minFreeGB,
      admitsBuildSlot: pressureLevel === "normal" && availableGB >= minFreeGB,
    };
  }

  reclaimStaleLeases(now = nowUnix()): boolean {
    const before = this.leasesDoc.leases.length;
    this.leasesDoc.leases = this.leasesDoc.leases.filter((lease) => {
      if (lease.expiresAt <= now) return false;
      if (typeof lease.ownerPID === "number" && lease.ownerPID > 0 && !isPIDAlive(lease.ownerPID)) return false;
      return true;
    });
    if (this.leasesDoc.leases.length !== before) {
      this.saveLeases();
      return true;
    }
    return false;
  }

  leasesSnapshot(ifChangedFrom?: string | null): Record<string, unknown> {
    this.reclaimStaleLeases();
    const buildDef = this.leasesDoc.definitions.find((d) => d.name === "build-slot");
    const memory = this.memoryStatus(buildDef?.minFreeMemoryGB ?? 4);
    if (ifChangedFrom && ifChangedFrom === this.leasesDoc.revision) {
      return { unchanged: true, revision: this.leasesDoc.revision };
    }
    return {
      leases: this.leasesDoc.leases,
      definitions: this.leasesDoc.definitions,
      memory,
      revision: this.leasesDoc.revision,
    };
  }

  acquireLease(input: {
    resource: string;
    ownerLabel: string;
    ownerTabID?: string;
    ownerGoalID?: string;
    ownerMilestoneID?: string;
    ownerPID?: number;
    ttlSeconds?: number;
  }): { status: number; body: Record<string, unknown> } {
    this.reclaimStaleLeases();
    const name = input.resource.trim();
    if (!name || name.length > 64) {
      return { status: 400, body: { error: "Provide a resource name (1-64 chars)." } };
    }
    let def = this.leasesDoc.definitions.find((d) => d.name === name);
    if (!def) {
      def = { name, capacity: 1, defaultTTLSeconds: 900, requiresMemoryAdmission: false, minFreeMemoryGB: 0 };
      this.leasesDoc.definitions.push(def);
    }
    if (def.requiresMemoryAdmission) {
      const mem = this.memoryStatus(def.minFreeMemoryGB);
      if (!mem.admitsBuildSlot) {
        return {
          status: 409,
          body: {
            error: `Memory admission denied for '${name}' (${mem.availableGB} GB free, requires ${mem.minFreeGB} GB, pressure: ${mem.pressureLevel}).`,
            memory: mem,
          },
        };
      }
    }
    const active = this.leasesDoc.leases.filter((l) => l.resource === name);
    if (active.length >= def.capacity) {
      return {
        status: 409,
        body: {
          error: `Resource '${name}' is at capacity (${active.length}/${def.capacity}).`,
          leases: this.leasesDoc.leases,
          revision: this.leasesDoc.revision,
        },
      };
    }
    const ttl = Math.max(30, Math.min(86_400, Math.round(input.ttlSeconds ?? def.defaultTTLSeconds)));
    const acquiredAt = nowUnix();
    const lease: HostResourceLease = {
      id: randomUUID().toUpperCase(),
      resource: name,
      ownerLabel: input.ownerLabel.trim() || "Cantrip",
      ownerTabID: input.ownerTabID ?? null,
      ownerGoalID: input.ownerGoalID ?? null,
      ownerMilestoneID: input.ownerMilestoneID ?? null,
      ownerPID: typeof input.ownerPID === "number" ? input.ownerPID : null,
      acquiredAt,
      expiresAt: acquiredAt + ttl,
      ttlSeconds: ttl,
    };
    this.leasesDoc.leases.push(lease);
    this.saveLeases();
    return { status: 201, body: { lease, ...this.leasesSnapshot() } };
  }

  releaseLease(id: string): { status: number; body: Record<string, unknown> } {
    if (!UUID_RE.test(id)) return { status: 400, body: { error: "Invalid lease ID." } };
    this.reclaimStaleLeases();
    const before = this.leasesDoc.leases.length;
    this.leasesDoc.leases = this.leasesDoc.leases.filter((l) => l.id.toUpperCase() !== id.toUpperCase());
    if (this.leasesDoc.leases.length === before) {
      return { status: 404, body: { error: "Lease not found." } };
    }
    this.saveLeases();
    return { status: 200, body: { released: true, ...this.leasesSnapshot() } };
  }

  releaseLeasesForGoal(goalID: string): void {
    const before = this.leasesDoc.leases.length;
    this.leasesDoc.leases = this.leasesDoc.leases.filter((l) => l.ownerGoalID?.toUpperCase() !== goalID.toUpperCase());
    if (this.leasesDoc.leases.length !== before) this.saveLeases();
  }

  // MARK: - Goals & Telemetry

  goalsSnapshot(ifChangedFrom?: string | null): Record<string, unknown> {
    this.sweepTimers();
    if (ifChangedFrom && ifChangedFrom === this.goalsDoc.revision) {
      return { unchanged: true, revision: this.goalsDoc.revision };
    }
    return { goals: this.goalsDoc.goals, revision: this.goalsDoc.revision };
  }

  createGoal(input: {
    title: string;
    summary?: string;
    milestones: Array<{ id: string; title: string; summary?: string; dependsOn?: string[]; requiredLeases?: string[] }>;
    budget?: Partial<HostGoalBudget>;
    telemetryCollectors?: HostTelemetryCollector[];
  }): { status: number; body: Record<string, unknown> } {
    const title = String(input.title ?? "").trim();
    if (!title) return { status: 400, body: { error: "Provide a goal title." } };
    if (!Array.isArray(input.milestones) || input.milestones.length === 0) {
      return { status: 400, body: { error: "Provide at least one milestone." } };
    }
    const milestones: HostGoalMilestone[] = input.milestones.map((m) => ({
      id: String(m.id ?? "").trim(),
      title: String(m.title ?? "").trim() || String(m.id ?? ""),
      summary: String(m.summary ?? ""),
      dependsOn: Array.isArray(m.dependsOn) ? m.dependsOn.map(String) : [],
      status: "pending",
      requiredLeases: Array.isArray(m.requiredLeases) ? m.requiredLeases.map(String) : [],
      activeLeaseIDs: [],
      iterations: 0,
      consecutiveSameErrorCount: 0,
    }));
    const cycleErr = validateMilestoneDAG(milestones);
    if (cycleErr) return { status: 400, body: { error: cycleErr } };

    // Mark root milestones with no dependencies ready/running.
    for (const ms of milestones) {
      if (ms.dependsOn.length === 0) ms.status = "running";
    }
    const now = nowUnix();
    const goal: HostGoal = {
      id: randomUUID().toUpperCase(),
      schemaVersion: 2,
      title,
      summary: String(input.summary ?? ""),
      status: "active",
      milestones,
      budget: {
        maxIterations: Math.max(1, Number(input.budget?.maxIterations ?? 12)),
        maxWallMinutes: Math.max(1, Number(input.budget?.maxWallMinutes ?? 120)),
        maxConsecutiveSameError: Math.max(1, Number(input.budget?.maxConsecutiveSameError ?? 3)),
      },
      iterations: 0,
      consecutiveSameErrorCount: 0,
      passedCount: 0,
      totalMilestones: milestones.length,
      createdAt: now,
      updatedAt: now,
      startedAt: now,
      pendingDecisionIDs: [],
      telemetryCollectors: Array.isArray(input.telemetryCollectors) ? input.telemetryCollectors : [],
      telemetrySnapshots: [],
      decisions: [],
    };
    this.goalsDoc.goals.unshift(goal);
    this.saveGoals();
    return { status: 201, body: { goal, goals: this.goalsDoc.goals, revision: this.goalsDoc.revision } };
  }

  goalAction(id: string, action: string, reason?: string): { status: number; body: Record<string, unknown> } {
    if (!UUID_RE.test(id)) return { status: 400, body: { error: "Invalid goal ID." } };
    const goal = this.goalsDoc.goals.find((g) => g.id.toUpperCase() === id.toUpperCase());
    if (!goal) return { status: 404, body: { error: "Goal not found." } };

    if (action === "pause") {
      if (goal.status !== "active") return { status: 409, body: { error: `Cannot pause a ${goal.status} goal.` } };
      goal.status = "paused";
      goal.tripReason = "userPaused";
      goal.tripDetail = reason?.trim() || "Paused by user.";
    } else if (action === "resume") {
      if (goal.status !== "paused" && goal.status !== "blocked") {
        return { status: 409, body: { error: `Cannot resume a ${goal.status} goal.` } };
      }
      goal.status = "active";
      goal.tripReason = null;
      goal.tripDetail = null;
      goal.consecutiveSameErrorCount = 0;
    } else if (action === "cancel") {
      goal.status = "cancelled";
      goal.finishedAt = nowUnix();
      goal.tripReason = "cancelled";
      goal.tripDetail = reason?.trim() || "Cancelled by user.";
      for (const d of this.goalsDoc.decisions) {
        if (d.goalID.toUpperCase() === goal.id.toUpperCase() && d.status === "pending") {
          d.status = "cancelled";
          d.resolvedAt = nowUnix();
        }
      }
      this.releaseLeasesForGoal(goal.id);
    } else if (action === "evaluate" || action === "advance") {
      this.advanceUnblockedMilestones(goal);
    } else {
      return { status: 400, body: { error: `Unknown goal action '${action}'.` } };
    }

    this.recomputeGoal(goal);
    this.saveGoals();
    return { status: 200, body: { goal, goals: this.goalsDoc.goals, revision: this.goalsDoc.revision } };
  }

  recordTelemetry(
    goalID: string,
    input: { milestoneID?: string; commitSHA?: string; metrics?: Record<string, number> },
  ): { status: number; body: Record<string, unknown> } {
    if (!UUID_RE.test(goalID)) return { status: 400, body: { error: "Invalid goal ID." } };
    const goal = this.goalsDoc.goals.find((g) => g.id.toUpperCase() === goalID.toUpperCase());
    if (!goal) return { status: 404, body: { error: "Goal not found." } };

    const prevSnap = goal.telemetrySnapshots[goal.telemetrySnapshots.length - 1];
    const metrics = input.metrics ?? {};
    const samples: HostTelemetrySample[] = [];
    let hasRegression = false;

    for (const col of goal.telemetryCollectors) {
      const value = metrics[col.id];
      if (typeof value !== "number" || !Number.isFinite(value)) continue;
      const prevSample = prevSnap?.samples.find((s) => s.collectorID === col.id);
      const refValue = col.baselineValue ?? prevSample?.value ?? null;
      let deltaPercent: number | null = null;
      let regressed = false;
      let reason: string | null = null;
      if (typeof refValue === "number" && refValue !== 0) {
        deltaPercent = Number((((value - refValue) / Math.abs(refValue)) * 100).toFixed(2));
        if (col.direction === "higherIsBetter" && deltaPercent < -col.tolerancePercent) {
          regressed = true;
          reason = `${col.label} dropped ${Math.abs(deltaPercent).toFixed(1)}% (tolerance ${col.tolerancePercent}%).`;
        } else if (col.direction === "lowerIsBetter" && deltaPercent > col.tolerancePercent) {
          regressed = true;
          reason = `${col.label} increased ${deltaPercent.toFixed(1)}% (tolerance ${col.tolerancePercent}%).`;
        }
      }
      if (regressed) hasRegression = true;
      samples.push({
        collectorID: col.id,
        label: col.label,
        unit: col.unit ?? null,
        direction: col.direction,
        value,
        baselineValue: col.baselineValue ?? null,
        previousValue: prevSample?.value ?? null,
        deltaPercent,
        regressed,
        reason,
      });
    }

    const snap: HostTelemetrySnapshot = {
      id: randomUUID().toUpperCase(),
      milestoneID: input.milestoneID ?? null,
      commitSHA: input.commitSHA ?? null,
      capturedAt: nowUnix(),
      samples,
      hasRegression,
      summary: hasRegression
        ? samples.filter((s) => s.regressed).map((s) => s.reason).filter(Boolean).join(" ")
        : samples.length ? `Captured ${samples.length} KPI sample(s) within tolerance.` : "No numeric KPI metrics supplied.",
    };
    goal.telemetrySnapshots.push(snap);
    if (goal.telemetrySnapshots.length > 50) goal.telemetrySnapshots = goal.telemetrySnapshots.slice(-50);

    if (hasRegression) {
      const shouldTrip = goal.telemetryCollectors.some(
        (c) => c.onRegression === "tripMilestone" && samples.some((s) => s.collectorID === c.id && s.regressed),
      );
      if (shouldTrip) {
        goal.status = "blocked";
        goal.tripReason = "telemetryRegression";
        goal.tripDetail = snap.summary;
      }
    }
    this.recomputeGoal(goal);
    this.saveGoals();
    return { status: 200, body: { snapshot: snap, goal, goals: this.goalsDoc.goals, revision: this.goalsDoc.revision } };
  }

  private advanceUnblockedMilestones(goal: HostGoal): void {
    const passed = new Set(goal.milestones.filter((m) => m.status === "passed").map((m) => m.id));
    for (const ms of goal.milestones) {
      if (ms.status === "pending" && ms.dependsOn.every((dep) => passed.has(dep))) {
        ms.status = "running";
        ms.waitingReason = null;
      }
    }
  }

  // MARK: - Non-Blocking Decision Queue

  decisionsSnapshot(ifChangedFrom?: string | null): Record<string, unknown> {
    this.sweepTimers();
    if (ifChangedFrom && ifChangedFrom === this.goalsDoc.revision) {
      return { unchanged: true, revision: this.goalsDoc.revision };
    }
    return { decisions: this.goalsDoc.decisions, revision: this.goalsDoc.revision };
  }

  enqueueDecision(input: {
    goalID: string;
    milestoneID: string;
    title: string;
    contextSummary?: string;
    options: HostDecisionOption[];
    recommendedOptionID?: string;
    riskLevel?: "low" | "medium" | "high";
    allowTimeoutDefault?: boolean;
    timeoutMinutes?: number;
  }): { status: number; body: Record<string, unknown> } {
    if (!UUID_RE.test(input.goalID)) return { status: 400, body: { error: "Invalid goalID." } };
    const goal = this.goalsDoc.goals.find((g) => g.id.toUpperCase() === input.goalID.toUpperCase());
    if (!goal) return { status: 404, body: { error: "Goal not found." } };
    const milestone = goal.milestones.find((m) => m.id === input.milestoneID);
    if (!milestone) return { status: 404, body: { error: "Milestone not found." } };
    if (!Array.isArray(input.options) || input.options.length < 2) {
      return { status: 400, body: { error: "Provide at least 2 options for a decision." } };
    }

    const riskLevel = input.riskLevel ?? "medium";
    const textForRiskCheck = `${input.title} ${input.contextSummary ?? ""} ${input.options.map((o) => o.label).join(" ")}`;
    // Strict Phase-2 safety invariant: auto-default ONLY when explicitly low-risk and free of sensitive side effects.
    const sensitive = SENSITIVE_DECISION_RE.test(textForRiskCheck);
    const allowTimeoutDefault = Boolean(input.allowTimeoutDefault && riskLevel === "low" && !sensitive);
    const timeoutMinutes = allowTimeoutDefault ? Math.max(1, Math.min(1440, Math.round(input.timeoutMinutes ?? 30))) : null;
    const now = nowUnix();

    const decision: HostGoalDecision = {
      id: randomUUID().toUpperCase(),
      goalID: goal.id,
      goalTitle: goal.title,
      milestoneID: milestone.id,
      title: String(input.title).trim(),
      contextSummary: String(input.contextSummary ?? ""),
      options: input.options,
      recommendedOptionID: input.recommendedOptionID ?? input.options.find((o) => o.recommended)?.id ?? input.options[0].id,
      riskLevel,
      allowTimeoutDefault,
      timeoutMinutes,
      expiresAt: timeoutMinutes !== null ? now + timeoutMinutes * 60 : null,
      status: "pending",
      createdAt: now,
    };
    this.goalsDoc.decisions.unshift(decision);
    // Pause ONLY this dependent milestone — parallel sibling tracks continue running!
    milestone.status = "waitingDecision";
    milestone.decisionItemID = decision.id;
    milestone.waitingReason = `Waiting for decision: ${decision.title}`;
    this.recomputeGoal(goal);
    this.saveGoals();
    return { status: 201, body: { decision, decisions: this.goalsDoc.decisions, revision: this.goalsDoc.revision } };
  }

  resolveDecision(id: string, optionID: string, source: string): { status: number; body: Record<string, unknown> } {
    if (!UUID_RE.test(id)) return { status: 400, body: { error: "Invalid decision ID." } };
    const decision = this.goalsDoc.decisions.find((d) => d.id.toUpperCase() === id.toUpperCase());
    if (!decision) return { status: 404, body: { error: "Decision not found." } };
    if (decision.status !== "pending") {
      return { status: 409, body: { error: `Decision is already ${decision.status}.` } };
    }
    const chosen = decision.options.find((o) => o.id === optionID);
    if (!chosen) return { status: 400, body: { error: `Unknown optionID '${optionID}'.` } };

    decision.status = "resolved";
    decision.selectedOptionID = chosen.id;
    decision.selectedBy = source.trim() || "User";
    decision.resolvedAt = nowUnix();

    const goal = this.goalsDoc.goals.find((g) => g.id.toUpperCase() === decision.goalID.toUpperCase());
    if (goal) {
      const ms = goal.milestones.find((m) => m.id === decision.milestoneID);
      if (ms && ms.status === "waitingDecision") {
        ms.status = "running";
        ms.waitingReason = null;
        ms.decisionItemID = null;
      }
      this.recomputeGoal(goal);
    }
    this.saveGoals();
    return { status: 200, body: { decision, decisions: this.goalsDoc.decisions, revision: this.goalsDoc.revision } };
  }

  /** Resolves expired low-risk auto-default decisions and reclaims expired/dead-PID leases. */
  sweepTimers(now = nowUnix()): void {
    this.reclaimStaleLeases(now);
    let mutated = false;
    for (const d of this.goalsDoc.decisions) {
      if (d.status === "pending" && d.riskLevel === "low" && d.allowTimeoutDefault && typeof d.expiresAt === "number" && d.expiresAt <= now) {
        const fallbackOpt = d.options.find((o) => o.id === d.recommendedOptionID) ?? d.options[0];
        if (!fallbackOpt) continue;
        d.status = "resolved";
        d.selectedOptionID = fallbackOpt.id;
        d.selectedBy = "timeout-default";
        d.resolvedAt = now;
        const goal = this.goalsDoc.goals.find((g) => g.id.toUpperCase() === d.goalID.toUpperCase());
        if (goal) {
          const ms = goal.milestones.find((m) => m.id === d.milestoneID);
          if (ms && ms.status === "waitingDecision") {
            ms.status = "running";
            ms.waitingReason = null;
            ms.decisionItemID = null;
          }
          this.recomputeGoal(goal);
        }
        mutated = true;
      }
    }
    if (mutated) this.saveGoals();
  }
}
