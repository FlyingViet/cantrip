import { describe, expect, it } from "vitest";
import type { RemoteMessage, RemoteSessionSummary } from "../src/gateway/api/types";
import {
  activitySummaryParts,
  buildTurnActivityModel,
  foldTurnConsultations,
  formatActivityDuration,
} from "../src/gateway/state/turnActivity";
import {
  extractReasoningTurns,
  hasTurnReasoning,
  reasoningChipSummary,
  reasoningPlainCopyText,
} from "../src/gateway/state/reasoningInspector";

function makeSession(messages: RemoteMessage[]): RemoteSessionSummary {
  return {
    id: "sess-1",
    title: "Cantrip",
    backend: "Copilot",
    isStreaming: false,
    isPrivate: false,
    isLocalPrivate: false,
    isLocked: false,
    isCantripHome: false,
    queuedCount: 0,
    messages,
  };
}

describe("TurnActivity (Option 1 Activity Strip & Inspector Timeline)", () => {
  const base = 1765500000;

  it("folds ask consultation handoff rows into their owning assistant turn", () => {
    const messages: RemoteMessage[] = [
      { id: "u1", role: "user", text: "Test & review", thinking: "", activities: [], isLocalPrivate: false, createdAt: base },
      { id: "a1", role: "assistant", text: "Done.", thinking: "", activities: [], isLocalPrivate: false, createdAt: base + 1 },
      {
        id: "h-ask",
        role: "handoff",
        text: "Consulted @Design Critic",
        thinking: "",
        activities: [],
        isLocalPrivate: false,
        activityOwnerMessageID: "a1",
        handoffResult: {
          delegationID: "d-1",
          tabID: "t-1",
          tabTitle: "Design Critic",
          summary: "Review Option 1 layout",
          state: "completed",
          detail: "GO",
          fullOutput: "GO — Option 1 looks clean.",
          startedAt: base + 10,
          updatedAt: base + 123,
          finishedAt: base + 123,
          kind: "ask",
          isAgent: true,
        },
      },
      {
        id: "h-non-ask",
        role: "handoff",
        text: "Done in Project Tab",
        thinking: "",
        activities: [],
        isLocalPrivate: false,
        handoffResult: {
          delegationID: "d-2",
          tabID: "t-2",
          tabTitle: "Sample Project",
          summary: "Shipped feature",
          state: "completed",
          detail: "Merged",
          startedAt: base + 5,
          updatedAt: base + 40,
          finishedAt: base + 40,
        },
      },
    ];

    const folded = foldTurnConsultations(messages);
    expect(folded.foldedIDs.has("h-ask")).toBe(true);
    expect(folded.foldedIDs.has("h-non-ask")).toBe(false);
    expect(folded.byOwner.get("a1")).toHaveLength(1);
  });

  it("orders timeline strictly by completion timestamp + sequence and tucks resolved failed builds", () => {
    const assistant: RemoteMessage = {
      id: "a1",
      role: "assistant",
      text: "Tests pass and review is complete.",
      thinking: "",
      activities: [],
      isLocalPrivate: false,
      createdAt: base,
      completedAt: base + 130,
      activityTimeline: [
        { id: "reasoning:1", kind: "reasoning", title: "Plan checks", state: "completed", startedAt: base + 1, finishedAt: base + 1, timelineAt: base + 1, sequence: 1 },
        { id: "build:b-fail", kind: "build", title: "swift test", state: "failed", startedAt: base + 2, finishedAt: base + 10, timelineAt: base + 10, sequence: 2, durationSeconds: 8, exitCode: 1, logText: "failed" },
        { id: "reasoning:2", kind: "reasoning", title: "Fix issue", state: "completed", startedAt: base + 12, finishedAt: base + 12, timelineAt: base + 12, sequence: 3 },
        { id: "build:b-pass", kind: "build", title: "swift test", state: "succeeded", startedAt: base + 15, finishedAt: base + 69, timelineAt: base + 69, sequence: 4, durationSeconds: 54, logText: "passed" },
      ],
    };
    const consults = [
      {
        delegationID: "d-1",
        tabID: "t-1",
        tabTitle: "Design Critic",
        summary: "Review strip",
        state: "completed" as const,
        detail: "GO",
        fullOutput: "GO",
        startedAt: base + 20,
        updatedAt: base + 120,
        finishedAt: base + 120,
        kind: "ask",
        isAgent: true,
      },
    ];

    const model = buildTurnActivityModel(assistant, consults, makeSession([assistant]), false);
    expect(model.timeline.map((e) => e.id)).toEqual([
      "reasoning:1",
      "build:b-fail",
      "reasoning:2",
      "build:b-pass",
      "consult:d-1",
    ]);
    expect(model.resolvedFailed.map((e) => e.id)).toEqual(["build:b-fail"]);
    expect(model.hasUnresolvedFailure).toBe(false);

    const summary = activitySummaryParts(model).map((p) => p.text).join(" · ");
    expect(summary).toContain("swift test 0:54");
    expect(summary).toContain("1 consult");
    expect(formatActivityDuration(54)).toBe("0:54");
    expect(formatActivityDuration(113)).toBe("1m 53s");
  });

  it("extracts per-turn reasoning scoped to the open tab and routes Inspector -> Reasoning", () => {
    const messages: RemoteMessage[] = [
      { id: "u1", role: "user", text: "Check layout", thinking: "", activities: [], isLocalPrivate: false, createdAt: base },
      {
        id: "a1",
        role: "assistant",
        author: "Copilot",
        text: "Fixed layout.",
        thinking: "",
        activities: [],
        isLocalPrivate: false,
        createdAt: base + 10,
        completedAt: base + 25,
        reasoningBytes: 512,
        reasoning: [
          { number: 1, title: "Inspect safe-area insets", text: "" },
          { number: 2, title: "Verify footer clearance", text: "" },
        ],
      },
      {
        id: "a2",
        role: "assistant",
        author: "Copilot",
        text: "Still verifying.",
        thinking: "Checking live streaming update path.",
        activities: [],
        isLocalPrivate: false,
        createdAt: base + 60,
      },
    ];
    const session = { ...makeSession(messages), isStreaming: true };
    const turns = extractReasoningTurns(session);
    expect(turns.map((t) => t.messageID)).toEqual(["a1", "a2"]);
    expect(turns.map((t) => t.turnNumber)).toEqual([1, 2]);
    expect(turns[0].isStreaming).toBe(false);
    expect(turns[1].isStreaming).toBe(true);
    expect(hasTurnReasoning(messages[0])).toBe(false);
    expect(hasTurnReasoning(messages[1])).toBe(true);
    expect(reasoningChipSummary(messages[1], false)).toBe("2 steps");
    expect(reasoningPlainCopyText([
      { number: 1, title: "Step A", text: "Full paragraph." },
    ])).toBe("1. Step A\nFull paragraph.");
    expect(turns[1].liveRevisionKey).toContain("a2|1|");
  });
});
