import { h } from "preact";
import { beforeEach, describe, expect, it, vi } from "vitest";

// The pane, kit and Home state touch the page and the preload bridge when they load.
vi.hoisted(() => {
  const noop = () => {};
  const scope = globalThis as Record<string, unknown>;
  Object.defineProperty(scope, "localStorage", { configurable: true, value: { getItem: () => null, setItem: noop, removeItem: noop } });
  scope.document = { addEventListener: noop, removeEventListener: noop, visibilityState: "visible" };
  scope.window = scope;
  scope.addEventListener = noop;
  scope.removeEventListener = noop;
});
const notices = vi.hoisted(() => [] as { id: string; title: string; body: string }[]);
vi.mock("../src/gateway/bridge", () => ({
  bridge: {
    key: "gateway-key", version: "test", platform: "win32", server: "", focused: true,
    status: { connected: true, route: "", message: "", server: "" },
    notifyApproval(notice: { id: string; title: string; body: string }) { notices.push(notice); },
    openSettings() {}, openExternal() {}, showLog() {}, onStatus() {}, onCommand() {}, onActive() {},
  },
  isWindows: true, primaryKeyLabel: "Ctrl+", shortcut: (keys: string) => keys,
}));
vi.mock("../src/gateway/api/client", async (importOriginal) => ({
  ...(await importOriginal<typeof import("../src/gateway/api/client")>()), api: vi.fn(),
}));

import { api } from "../src/gateway/api/client";
import type { RemoteActionCard, RemoteChildResult, RemoteSessionSummary } from "../src/gateway/api/types";
import {
  approvalFocus, approvalForRepository, openApprovals, refreshApprovals, resetApprovals, setApprovalsShown, shownApprovals,
} from "../src/gateway/state/approvals";
import * as nav from "../src/gateway/state/nav";
import * as remote from "../src/gateway/state/remote";
import { inspectorAttentionCount } from "../src/gateway/ui/inspector/InspectorPane";
import { ChildChip } from "../src/gateway/ui/transcript/ChildTabs";
import { approvalNotice } from "../src/main/approvalNotice";

const apiMock = vi.mocked(api);
const card = (id: string, createdAt: number, more: Partial<RemoteActionCard> = {}): RemoteActionCard => ({
  id, kind: "gates_trust", headline: `Card ${id}`, targetSummary: `repo-${id}`, state: "pending", revision: 1, payloadDigest: "d",
  actions: ["approve", "cancel"], createdAt, updatedAt: 99, ...more,
} as RemoteActionCard);
const ids = () => shownApprovals.value.map((item) => item.id);
let list: { actions: RemoteActionCard[]; revision: string };

describe("open approvals", () => {
  beforeEach(() => {
    resetApprovals();
    nav.inspectorOpen.value = false;
    setApprovalsShown(false);
    notices.length = 0;
    list = { actions: [card("old", 1), card("new", 5)], revision: "r1" };
    apiMock.mockReset();
    apiMock.mockImplementation(async (path: string) => {
      if (path === "/api/v1/actions/open") return list as never;
      if (path.startsWith("/api/v1/actions/")) return { action: card(path.split("/").at(-1)!, 5, { state: "succeeded", actions: [] }) } as never;
      throw new Error("offline");
    });
  });

  it("lists every open card newest first, read only when the Mac's revision moves", async () => {
    await refreshApprovals(undefined);
    expect(apiMock).not.toHaveBeenCalled();
    await refreshApprovals("r1");
    await refreshApprovals("r1");
    expect(apiMock.mock.calls.map((call) => call[0])).toEqual(["/api/v1/actions/open"]);
    expect(ids()).toEqual(["new", "old"]);
  });

  it("tries again after a failed read", async () => {
    apiMock.mockRejectedValueOnce(new Error("offline"));
    await refreshApprovals("r1");
    expect(ids()).toEqual([]);
    await refreshApprovals("r1");
    expect(ids()).toEqual(["new", "old"]);
  });

  it("counts open cards with the questions waiting, and nothing at zero", async () => {
    expect(inspectorAttentionCount()).toBe(0);
    remote.sessions.value = [{ id: "s", pendingInputCount: 1 } as RemoteSessionSummary];
    await refreshApprovals("r1");
    expect(inspectorAttentionCount()).toBe(3);
    remote.sessions.value = [];
  });

  it("keeps an answered card's receipt until the pane closes", async () => {
    await refreshApprovals("r1");
    setApprovalsShown(true);
    list = { actions: [card("old", 1)], revision: "r2" };
    await refreshApprovals("r2");
    expect(ids()).toEqual(["new", "old"]);
    expect(shownApprovals.value[0].state).toBe("succeeded");
    expect(openApprovals.value).toHaveLength(1);
    setApprovalsShown(false);
    expect(ids()).toEqual(["old"]);
  });

  it("notifies once for a card raised while connected, not for those already waiting", async () => {
    await refreshApprovals("r1");
    expect(notices).toEqual([]);
    list = { actions: [card("third", 9), ...list.actions], revision: "r2" };
    await refreshApprovals("r2");
    await refreshApprovals("r2");
    expect(notices).toEqual([{ id: "third", title: "Waiting for your approval", body: "Card third" }]);
  });

  it("opens Live at the card, from a tab and from an agent, also when it was already answered", async () => {
    await refreshApprovals("r1");
    nav.inspectorSegment.value = "activity";
    nav.openApproval("gone");
    expect([nav.inspectorOpen.value, nav.inspectorSegment.value, approvalFocus.value]).toEqual([true, "live", "gone"]);
    await refreshApprovals("r1");
    expect(ids()).toContain("gone");
    nav.openAgentID.value = "agent";
    nav.openApproval("old");
    expect(nav.agentInspectorSegment.value).toBe("live");
    nav.openAgentID.value = null;
  });

  it("opens the child's own repository card from its label", async () => {
    await refreshApprovals("r1");
    expect(approvalForRepository("repo-old")).toBe("old");
    expect(approvalForRepository("elsewhere")).toBe("old"); // the first the Mac lists
    const chip = (more: Partial<RemoteChildResult>) => h(ChildChip, { child: { state: "finished", statusLine: "Waiting for your approval", repoName: "repo-old", ...more } as RemoteChildResult });
    const rendered = (node: ReturnType<typeof chip>) => (node.type as (props: unknown) => { type: string; props: { onClick?: () => void } })(node.props);
    expect(rendered(chip({})).type).toBe("span");
    const button = rendered(chip({ waitsForApproval: true }));
    expect(button.type).toBe("button");
    button.props.onClick?.();
    expect(approvalFocus.value).toBe("old");
  });

  it("shows a notification only for a well-formed request from the page", () => {
    expect(approvalNotice({ id: "A-1", title: "Waiting", body: "x".repeat(400) })).toEqual({ id: "A-1", title: "Waiting", body: "x".repeat(240) });
    for (const bad of [null, "x", { id: "../x", title: "t" }, { id: "a", title: " " }, { id: 4, title: "t" }]) expect(approvalNotice(bad)).toBeNull();
  });
});
