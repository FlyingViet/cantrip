// Pure Goal-Driven Autonomy helpers matching CantripAutonomyModels.swift & CantripAutonomyViews.swift.
import type {
  CantripGoal,
  DecisionsResponse,
  GoalDecision,
  GoalTelemetrySample,
  GoalTelemetrySnapshot,
  GoalsResponse,
  HardwareGateEvaluation,
  LeasesResponse,
  ResourceDefinition,
  ResourceLease,
  ResourceMemoryStatus,
} from "../api/types";

export interface ParsedGoals {
  unchanged: boolean;
  revision: string | null;
  goals: CantripGoal[];
}

export interface ParsedDecisions {
  unchanged: boolean;
  revision: string | null;
  decisions: GoalDecision[];
}

export interface ParsedLeases {
  unchanged: boolean;
  revision: string | null;
  leases: ResourceLease[];
  definitions: ResourceDefinition[];
  memory: ResourceMemoryStatus | null;
  hardwareGates: HardwareGateEvaluation[];
}

export function parseGoalsResponse(raw: GoalsResponse, expectedRevision: string | null): ParsedGoals {
  const revision = typeof raw?.revision === "string" ? raw.revision : null;
  if (raw?.unchanged === true) {
    if (!expectedRevision || revision !== expectedRevision) {
      throw new Error("The host sent an invalid unchanged goals response.");
    }
    return { unchanged: true, revision, goals: [] };
  }
  if (!Array.isArray(raw?.goals)) throw new Error("The host sent an incomplete goals snapshot.");
  return { unchanged: false, revision, goals: raw.goals };
}

export function parseDecisionsResponse(raw: DecisionsResponse, expectedRevision: string | null): ParsedDecisions {
  const revision = typeof raw?.revision === "string" ? raw.revision : null;
  if (raw?.unchanged === true) {
    if (!expectedRevision || revision !== expectedRevision) {
      throw new Error("The host sent an invalid unchanged decisions response.");
    }
    return { unchanged: true, revision, decisions: [] };
  }
  if (!Array.isArray(raw?.decisions)) throw new Error("The host sent an incomplete decisions snapshot.");
  return { unchanged: false, revision, decisions: raw.decisions };
}

export function parseLeasesResponse(raw: LeasesResponse, expectedRevision: string | null): ParsedLeases {
  const revision = typeof raw?.revision === "string" ? raw.revision : null;
  if (raw?.unchanged === true) {
    if (!expectedRevision || revision !== expectedRevision) {
      throw new Error("The host sent an invalid unchanged leases response.");
    }
    return { unchanged: true, revision, leases: [], definitions: [], memory: null, hardwareGates: [] };
  }
  if (!Array.isArray(raw?.leases)) throw new Error("The host sent an incomplete leases snapshot.");
  return {
    unchanged: false,
    revision,
    leases: raw.leases,
    definitions: Array.isArray(raw.definitions) ? raw.definitions : [],
    memory: raw.memory ?? null,
    hardwareGates: Array.isArray(raw.hardwareGates) ? raw.hardwareGates : [],
  };
}

export function isGoalTerminal(goal: Pick<CantripGoal, "status">): boolean {
  return goal.status === "completed" || goal.status === "failed" || goal.status === "cancelled";
}

export function canPauseGoal(goal: Pick<CantripGoal, "status">): boolean {
  return goal.status === "active";
}

export function canResumeGoal(goal: Pick<CantripGoal, "status">): boolean {
  return goal.status === "paused" || goal.status === "blocked";
}

export function goalProgressFraction(goal: Pick<CantripGoal, "passedCount" | "totalMilestones">): number {
  if (!goal.totalMilestones || goal.totalMilestones <= 0) return 0;
  return Math.min(1, Math.max(0, goal.passedCount / goal.totalMilestones));
}

export function latestGoalTelemetry(goal: Pick<CantripGoal, "telemetrySnapshots">): GoalTelemetrySnapshot | null {
  const list = goal.telemetrySnapshots;
  return list && list.length > 0 ? list[list.length - 1] : null;
}

export function pendingDecisionsOf(decisions: readonly GoalDecision[] | null | undefined): GoalDecision[] {
  if (!decisions?.length) return [];
  return decisions.filter((item) => item.status === "pending");
}

export function activeGoalsCount(goals: readonly CantripGoal[] | null | undefined): number {
  if (!goals?.length) return 0;
  return goals.filter((goal) => !isGoalTerminal(goal)).length;
}

export function canDecisionAutoDefault(decision: Pick<GoalDecision, "riskLevel" | "allowTimeoutDefault" | "expiresAt">): boolean {
  return decision.riskLevel === "low" && decision.allowTimeoutDefault === true && typeof decision.expiresAt === "number";
}

export function decisionCountdownMinutes(decision: Pick<GoalDecision, "expiresAt">, nowMs: number): number {
  if (typeof decision.expiresAt !== "number") return 0;
  return Math.max(0, Math.floor((decision.expiresAt - nowMs / 1000) / 60));
}

export function formatTelemetryValue(sample: Pick<GoalTelemetrySample, "value" | "unit">): string {
  const num = Number.isInteger(sample.value) ? String(sample.value) : sample.value.toFixed(2).replace(/\.?0+$/, "");
  return sample.unit ? `${num} ${sample.unit}` : num;
}

export function formatDeltaPercent(delta: number | null | undefined): string | null {
  if (typeof delta !== "number" || !Number.isFinite(delta)) return null;
  const sign = delta > 0 ? "+" : "";
  return `${sign}${delta.toFixed(1)}%`;
}

export function leaseRemainingLabel(lease: Pick<ResourceLease, "expiresAt">, nowMs: number): string {
  const secs = Math.max(0, Math.round(lease.expiresAt - nowMs / 1000));
  if (secs < 60) return `${secs}s left`;
  const mins = Math.floor(secs / 60);
  if (mins < 60) return `${mins}m left`;
  const hrs = Math.floor(mins / 60);
  return `${hrs}h ${mins % 60}m left`;
}

export type GoalTone = "green" | "amber" | "red" | "accent" | "muted";

export function goalStatusTone(status: string): GoalTone {
  switch (status) {
    case "completed":
    case "passed":
      return "green";
    case "active":
    case "running":
      return "accent";
    case "paused":
    case "blocked":
    case "waiting":
    case "waitingDecision":
      return "amber";
    case "failed":
      return "red";
    default:
      return "muted";
  }
}

export function formatAutonomyStatus(status: string): string {
  switch (status) {
    case "waitingDecision":
      return "Waiting Decision";
    case "inProgress":
      return "In Progress";
    default:
      return status.replace(/([a-z])([A-Z])/g, "$1 $2");
  }
}
