import { describe, expect, it } from "vitest";
import {
  activeGoalsCount,
  canDecisionAutoDefault,
  canPauseGoal,
  canResumeGoal,
  decisionCountdownMinutes,
  formatAutonomyStatus,
  formatDeltaPercent,
  formatTelemetryValue,
  goalProgressFraction,
  goalStatusTone,
  isGoalTerminal,
  latestGoalTelemetry,
  leaseRemainingLabel,
  parseDecisionsResponse,
  parseGoalsResponse,
  parseLeasesResponse,
  pendingDecisionsOf,
} from "../src/gateway/state/autonomy";
import type { CantripGoal, GoalDecision } from "../src/gateway/api/types";

const sampleGoal: CantripGoal = {
  id: "11111111-2222-3333-4444-555555555555",
  title: "Ship Windows Phase 2",
  summary: "Autonomy UI + Fallback HTTPS + QR pairing",
  status: "active",
  milestones: [
    { id: "m1", title: "Autonomy API", summary: "Wire routes", dependsOn: [], status: "passed", requiredLeases: [], activeLeaseIDs: [] },
    { id: "m2", title: "Autonomy UI", summary: "Render cards", dependsOn: ["m1"], status: "running", requiredLeases: ["build-slot"], activeLeaseIDs: ["l1"] },
  ],
  budget: { maxIterations: 12, maxWallMinutes: 60, maxConsecutiveSameError: 3 },
  iterations: 2,
  consecutiveSameErrorCount: 0,
  passedCount: 1,
  totalMilestones: 2,
  createdAt: 1700000000,
  updatedAt: 1700000100,
  telemetrySnapshots: [
    {
      id: "snap-1",
      capturedAt: 1700000090,
      hasRegression: true,
      summary: "FPS dropped",
      samples: [
        { collectorID: "fps", label: "FPS", unit: "fps", direction: "higherIsBetter", value: 27.5, deltaPercent: -8.3, regressed: true },
        { collectorID: "ram", label: "RAM", unit: "GB", direction: "lowerIsBetter", value: 4, deltaPercent: 0, regressed: false },
      ],
    },
  ],
};

const sampleDecision: GoalDecision = {
  id: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",
  goalID: sampleGoal.id,
  goalTitle: sampleGoal.title,
  milestoneID: "m2",
  title: "Pick packaging mode",
  contextSummary: "NSIS vs portable exe",
  options: [
    { id: "nsis", label: "NSIS installer", recommended: true },
    { id: "portable", label: "Portable exe" },
  ],
  recommendedOptionID: "nsis",
  riskLevel: "low",
  allowTimeoutDefault: true,
  timeoutMinutes: 15,
  expiresAt: 1700001000,
  status: "pending",
  createdAt: 1700000100,
};

describe("Autonomy Phase 1 & 2 state parsing and helpers", () => {
  it("parses goals, decisions, and leases snapshots with revision-checked unchanged handling", () => {
    const g = parseGoalsResponse({ goals: [sampleGoal], revision: "r1" }, null);
    expect(g.unchanged).toBe(false);
    expect(g.goals).toHaveLength(1);
    expect(parseGoalsResponse({ unchanged: true, revision: "r1" }, "r1").unchanged).toBe(true);
    expect(() => parseGoalsResponse({ unchanged: true, revision: "r2" }, "r1")).toThrow();

    const d = parseDecisionsResponse({ decisions: [sampleDecision], revision: "d1" }, null);
    expect(d.decisions).toHaveLength(1);
    expect(parseDecisionsResponse({ unchanged: true, revision: "d1" }, "d1").unchanged).toBe(true);
    expect(() => parseDecisionsResponse({ unchanged: true, revision: "d1" }, null)).toThrow();

    const l = parseLeasesResponse(
      {
        leases: [
          {
            id: "l1",
            resource: "build-slot",
            ownerLabel: "Cantrip CI",
            acquiredAt: 1700000000,
            expiresAt: 1700003900,
            ttlSeconds: 3900,
          },
        ],
        definitions: [{ name: "build-slot", capacity: 1, defaultTTLSeconds: 1800, requiresMemoryAdmission: true, minFreeMemoryGB: 4 }],
        memory: { pressureLevel: "normal", availableGB: 10.2, minFreeGB: 4, admitsBuildSlot: true },
        revision: "l-rev",
      },
      null,
    );
    expect(l.leases).toHaveLength(1);
    expect(l.memory?.admitsBuildSlot).toBe(true);
    expect(leaseRemainingLabel(l.leases[0], 1700000000 * 1000)).toBe("1h 5m left");
  });

  it("computes goal lifecycle, telemetry formatting, and decision countdowns accurately", () => {
    expect(isGoalTerminal(sampleGoal)).toBe(false);
    expect(canPauseGoal(sampleGoal)).toBe(true);
    expect(canResumeGoal(sampleGoal)).toBe(false);
    expect(canResumeGoal({ status: "blocked" })).toBe(true);
    expect(isGoalTerminal({ status: "completed" })).toBe(true);
    expect(goalProgressFraction(sampleGoal)).toBe(0.5);
    expect(activeGoalsCount([sampleGoal, { ...sampleGoal, id: "done", status: "completed" }])).toBe(1);
    expect(goalStatusTone("completed")).toBe("green");
    expect(goalStatusTone("blocked")).toBe("amber");
    expect(goalStatusTone("waitingDecision")).toBe("amber");
    expect(formatAutonomyStatus("waitingDecision")).toBe("Waiting Decision");
    expect(goalStatusTone("failed")).toBe("red");

    const latest = latestGoalTelemetry(sampleGoal)!;
    expect(formatTelemetryValue(latest.samples[0])).toBe("27.5 fps");
    expect(formatTelemetryValue(latest.samples[1])).toBe("4 GB");
    expect(formatDeltaPercent(-8.3)).toBe("-8.3%");
    expect(formatDeltaPercent(3.25)).toBe("+3.3%");
    expect(formatDeltaPercent(null)).toBeNull();

    expect(pendingDecisionsOf([sampleDecision, { ...sampleDecision, id: "resolved", status: "resolved" }])).toHaveLength(1);
    expect(canDecisionAutoDefault(sampleDecision)).toBe(true);
    expect(canDecisionAutoDefault({ ...sampleDecision, riskLevel: "high" })).toBe(false);
    expect(decisionCountdownMinutes(sampleDecision, 1700000100 * 1000)).toBe(15);
  });
});
