import { describe, expect, it, vi } from "vitest";

// The sheet touches the page and the preload bridge when it loads. A hidden page never schedules polls, so only
// the calls made here reach `fetch`.
vi.hoisted(() => {
  const noop = () => {};
  const scope = globalThis as Record<string, unknown>;
  const stored = new Map<string, string>();
  Object.defineProperty(scope, "localStorage", {
    configurable: true,
    value: { getItem: (key: string) => stored.get(key) ?? null, setItem: (key: string, value: string) => void stored.set(key, value), removeItem: (key: string) => void stored.delete(key) },
  });
  scope.document = { addEventListener: noop, removeEventListener: noop, visibilityState: "hidden" };
  scope.window = scope;
  scope.addEventListener = noop;
  scope.removeEventListener = noop;
});
vi.mock("../src/gateway/bridge", () => ({
  bridge: {
    key: "gateway-key", version: "test", platform: "win32", server: "", focused: true,
    status: { connected: true, route: "", message: "", server: "" },
    openSettings() {}, openExternal() {}, showLog() {}, onStatus() {}, onCommand() {}, onActive() {},
  },
  isWindows: true,
  primaryKeyLabel: "Ctrl+",
  shortcut: (keys: string) => keys,
}));

import type { RemoteSessionSummary } from "../src/gateway/api/types";
import { tabRowDetail } from "../src/gateway/state/format";
import * as nav from "../src/gateway/state/nav";
import * as remote from "../src/gateway/state/remote";
import { tabActions } from "../src/gateway/ui/tabActions";
import { placementFooter } from "../src/gateway/ui/sheets/sheetLogic";

const tab = (extra: Partial<RemoteSessionSummary> = {}) => ({ id: "a", title: "A", isStreaming: false, queuedCount: 0, preview: "Done.", ...extra }) as RemoteSessionSummary;
const macs = [{ id: "mini", name: "Desk A", current: true }, { id: "studio", name: "Desk B" }];
const runsOn = (session: RemoteSessionSummary) => tabActions(session).find((entry) => "label" in entry && entry.label?.startsWith("Runs On"));

describe("a tab's device", () => {
  it("is offered only when another device could run the tab", () => {
    remote.clusterDevices.value = [];
    expect(runsOn(tab())).toBeUndefined();
    remote.clusterDevices.value = macs;
    expect(runsOn(tab())).toMatchObject({ label: "Runs On Desk A\u2026" });
    expect(runsOn(tab({ device: { id: "studio", name: "Desk B", online: true } }))).toMatchObject({ label: "Runs On Desk B\u2026" });
    expect(runsOn(tab({ isLocalPrivate: true }))).toBeUndefined();
    expect(runsOn(tab({ isMuse: true }))).toBeUndefined();
    (runsOn(tab()) as { onSelect: () => void }).onSelect();
    expect(nav.sheet.value).toEqual({ kind: "tabDevice", sessionID: "a" });
    nav.sheet.value = null;
    remote.clusterDevices.value = [];
  });

  it("shows in the tab's row, with how a move goes", () => {
    expect(tabRowDetail(tab())?.text).toBe("Done.");
    expect(tabRowDetail(tab({ device: { id: "studio", name: "Desk B", online: true } }))).toEqual({ text: "Desk B · Done.", active: false });
    expect(tabRowDetail(tab({ device: { id: "studio", name: "Desk B", online: false } }))?.text).toBe("Desk B is offline");
    expect(tabRowDetail(tab({ device: { state: "moving", to: "Desk B" } }))).toEqual({ text: "Moving to Desk B…", active: true });
    expect(tabRowDetail(tab({ device: { state: "failed", to: "Desk B" } }))?.text).toBe("Couldn\u2019t move to Desk B");
  });

  it("says why a tab stays", () => {
    const pinned = "It used Mail, which stays on this device.";
    expect(placementFooter({ devices: macs, reason: pinned }, undefined, null)).toBe(pinned);
    expect(placementFooter({ devices: macs }, undefined, "working")).toContain("moves at its next step");
    expect(placementFooter({ devices: macs }, undefined, "checking")).toContain("checks are running");
    expect(placementFooter({ devices: macs, canStay: true }, { state: "moving", to: "Desk B", message: "Finishing the current step" }, "working")).toBe("Moving to Desk B at its next step.");
    expect(placementFooter({ devices: macs }, { state: "moving", to: "Desk B", message: "Copying the tab" }, null)).toBe("Moving to Desk B. Copying the tab…");
  });
});
