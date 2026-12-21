import { describe, expect, it } from "vitest";
import type { RemoteSessionSummary } from "../src/gateway/api/types";
import { activeWaitSummary, checksSummary, isRunningChecks, isWaitingTab, tabRowDetail, tabState, waitingTabs } from "../src/gateway/state/format";
import {
  collapsedSections, LOOSE_ID, movedSections, normalizeSectionName, partitionTabs, sectionDropPosition, sectionNameError, sectionOf, tabGroups,
  toggleCollapsed, visibleTabs,
} from "../src/gateway/state/sections";

const tab = (id: string, extra: Partial<RemoteSessionSummary> = {}) => ({ id, title: id, isStreaming: false, ...extra }) as RemoteSessionSummary;
const sections = [{ id: "s1", name: "Work" }, { id: "s2", name: "Home" }];

describe("tab sections", () => {
  it("keeps a flat list without sections", () => {
    expect(tabGroups([tab("a")], [])).toBeNull();
  });

  it("puts sections in the Mac's order, then unfiled tabs last", () => {
    const groups = tabGroups([tab("a"), tab("b", { sectionID: "s2" }), tab("c", { sectionID: "s1" }), tab("d", { sectionID: "gone" })], sections)!;
    expect(groups.map((group) => group.name)).toEqual(["Work", "Home", "Tabs"]);
    expect(groups.map((group) => group.sessions.map((item) => item.id))).toEqual([["c"], ["b"], ["a", "d"]]);
    expect(groups[2].id).toBe(LOOSE_ID);
    expect(sectionOf(tab("x", { sectionID: "gone" }), sections)).toBeNull();
    expect(sectionOf(tab("x", { sectionID: "s2" }), sections)).toBe("s2");
  });

  it("reorders sections like the Mac: a dropped header takes the target's place, Tabs means last", () => {
    const three = [...sections, { id: "s3", name: "Games" }];
    expect(sectionDropPosition(three, "s1")).toBe(0);
    expect(sectionDropPosition(three, "s3")).toBe(2);
    expect(sectionDropPosition(three, LOOSE_ID)).toBe(2);
    expect(movedSections(three, "s3", 0).map((section) => section.id)).toEqual(["s3", "s1", "s2"]);
    expect(movedSections(three, "s1", 2).map((section) => section.id)).toEqual(["s2", "s3", "s1"]);
    expect(movedSections(three, "s1", 1).map((section) => section.id)).toEqual(["s2", "s1", "s3"]);
    for (const [id, position] of [["s1", 0], ["s1", -1], ["s3", 3], ["gone", 0]] as const) {
      expect(movedSections(three, id, position)).toBe(three);
    }
  });

  it("keeps the open, working, waiting and needs-input tabs of a collapsed section", () => {
    const group = tabGroups([tab("a", { sectionID: "s1" }), tab("b", { sectionID: "s1", isStreaming: true }),
      tab("c", { sectionID: "s1", pendingInputCount: 2 }), tab("w", { sectionID: "s1", isWaiting: true, activeWaitCount: 1, activeWaitTitles: ["Wait for CI"] }),
      tab("d", { sectionID: "s1" })], sections)!.find((item) => item.id === "s1")!;
    expect(visibleTabs(group, false, null).map((item) => item.id)).toEqual(["a", "b", "c", "w", "d"]);
    expect(visibleTabs(group, true, null).map((item) => item.id)).toEqual(["b", "c", "w"]);
    expect(visibleTabs(group, true, "d").map((item) => item.id)).toEqual(["b", "c", "w", "d"]);
  });

  it("remembers collapsed sections per Mac", () => {
    const store = new Map<string, string>();
    const storage = { getItem: (key: string) => store.get(key) ?? null, setItem: (key: string, value: string) => { store.set(key, value); } };
    toggleCollapsed(storage, "mini", "s1");
    expect([...collapsedSections(storage, "mini")]).toEqual(["s1"]);
    expect(collapsedSections(storage, "laptop").size).toBe(0);
    toggleCollapsed(storage, "mini", "s1");
    expect(collapsedSections(storage, "mini").size).toBe(0);
    store.set("gateway.collapsedTabSections", "not json");
    expect(collapsedSections(storage, "mini").size).toBe(0);
  });

  it("checks section names like the Mac", () => {
    expect(normalizeSectionName("  Work \n stuff ")).toBe("Work stuff");
    expect(sectionNameError("   ")).toMatch(/name/);
    expect(sectionNameError("x".repeat(41))).toMatch(/40/);
    expect(sectionNameError("x".repeat(40))).toBeNull();
  });

  it("distinguishes waiting tab state, deadlines, and precedence", () => {
    const now = Date.now();
    const until = Math.floor(now / 1000) + 1800;
    const waiting = tab("w1", {
      isWaiting: true,
      activeWaitCount: 1,
      activeWaitTitles: ["Mac Studio benchmark"],
      activeWaits: [{ id: "wait-1", title: "Mac Studio benchmark", until }],
      activeWaitUntil: until,
      queuedCount: 0,
    });
    expect(isWaitingTab(waiting)).toBe(true);
    expect(tabState(waiting, "connected")).toBe("Waiting");
    const detail = tabRowDetail(waiting);
    expect(detail?.waiting).toBe(true);
    expect(detail?.text).toContain("Waiting on “Mac Studio benchmark”");
    expect(detail?.text).toContain("until ");

    const legacyWaiting = tab("w2", { activeWaitCount: 2, activeWaitTitles: ["CI", "Deploy"], queuedCount: 0 });
    expect(isWaitingTab(legacyWaiting)).toBe(true);
    expect(activeWaitSummary(legacyWaiting, now)).toBe("Waiting on 2 waits");

    const streamingWithWait = tab("w3", { isStreaming: true, activeWaitCount: 1, activeWaitTitles: ["CI"], queuedCount: 0 });
    expect(isWaitingTab(streamingWithWait)).toBe(false);
    expect(tabState(streamingWithWait, "connected")).toBe("Working");

    const inputWithWait = tab("w4", { pendingInputCount: 1, activeWaitCount: 1, activeWaitTitles: ["CI"], queuedCount: 0 });
    expect(isWaitingTab(inputWithWait)).toBe(false);
    expect(tabState(inputWithWait, "connected")).toBe("Needs input");

    expect(waitingTabs([waiting, legacyWaiting, streamingWithWait, inputWithWait, tab("idle")])).toBe(2);
  });

  it("partitions active/busy/pinned tabs above idle tabs with parent-child cohesion", () => {
    const idle1 = tab("idle1");
    const busy = tab("busy", { isStreaming: true });
    const pinned = tab("pinned", { isLocked: true });
    const open = tab("open");
    const parent = tab("parent");
    const child = tab("child", { parentID: "parent", isStreaming: true });
    const res = partitionTabs([idle1, busy, pinned, open, parent, child], "open");
    expect(res.active.map((t) => t.id)).toEqual(["busy", "pinned", "open", "parent", "child"]);
    expect(res.idle.map((t) => t.id)).toEqual(["idle1"]);
  });

  it("lists tabs running checks (a child's merge gates, the parent it holds) under Active with their own label", () => {
    const parent = tab("parent", {
      childMergeHold: true, checksRunning: true,
      checksDetail: "Child tab “Collapse reasoning step” · Merging · running checks (iOS launch gate)",
    });
    const child = tab("child", { parentID: "parent", checksRunning: true, checksDetail: "Merging · running checks (iOS launch gate)" });
    const idle = tab("idle");
    // Dec 19: both showed Idle while the merge and its retry ran.
    const { active, idle: rest } = partitionTabs([idle, parent, child], null);
    expect(active.map((item) => item.id)).toEqual(["parent", "child"]);
    expect(rest.map((item) => item.id)).toEqual(["idle"]);
    const group = tabGroups([idle, parent, child].map((item) => ({ ...item, sectionID: "s1" })), sections)![0];
    expect(visibleTabs(group, true, null).map((item) => item.id)).toEqual(["parent", "child"]);
    expect(isRunningChecks(child)).toBe(true);
    expect(tabState(child, "connected")).toBe("Checks running");
    expect(tabRowDetail(child)).toEqual({ text: "Merging · running checks (iOS launch gate)", active: true });
    expect(tabRowDetail({ ...parent, queuedCount: 2 })?.text)
      .toBe("Child tab “Collapse reasoning step” · Merging · running checks (iOS launch gate) · 2 queued");
    expect(checksSummary(tab("x", { checksRunning: true }))).toBe("Checks running");
  });

  it("keeps working and needs-input above checks, checks above a wait, and older Macs idle", () => {
    expect(tabState(tab("w", { isStreaming: true, checksRunning: true }), "connected")).toBe("Working");
    expect(tabState(tab("q", { pendingInputCount: 1, checksRunning: true }), "connected")).toBe("Needs input");
    const both = tab("b", { checksRunning: true, isWaiting: true, activeWaitCount: 1, activeWaitTitles: ["Bench"] });
    expect(isRunningChecks(both)).toBe(true);
    expect(isWaitingTab(both)).toBe(false);
    expect(waitingTabs([both, tab("wait", { isWaiting: true, activeWaitCount: 1 })])).toBe(1);
    expect(tabState(tab("wait", { isWaiting: true, activeWaitCount: 1 }), "connected")).toBe("Waiting");
    const legacy = tab("legacy", { childMergeHold: true });
    expect(isRunningChecks(legacy)).toBe(false);
    expect(partitionTabs([legacy], null).idle.map((item) => item.id)).toEqual(["legacy"]);
  });
});
