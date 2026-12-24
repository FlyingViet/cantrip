import { describe, expect, it, vi } from "vitest";

// The transcript modules touch the page and the preload bridge when they load.
vi.hoisted(() => {
  const noop = () => {};
  const scope = globalThis as Record<string, unknown>;
  const stored = new Map<string, string>();
  Object.defineProperty(scope, "localStorage", {
    configurable: true,
    value: { getItem: (key: string) => stored.get(key) ?? null, setItem: (key: string, value: string) => void stored.set(key, value), removeItem: (key: string) => void stored.delete(key) },
  });
  scope.document = { addEventListener: noop, removeEventListener: noop, visibilityState: "visible" };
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

import type { RemoteMessage, RemoteSessionSummary } from "../src/gateway/api/types";
import { MessageRow } from "../src/gateway/ui/transcript/Message";
import { TurnEndLine } from "../src/gateway/ui/transcript/TurnEndLine";

interface VNode { type: unknown; props: Record<string, unknown> & { children?: unknown } }
const isVNode = (value: unknown): value is VNode => typeof value === "object" && value !== null && "type" in value && "props" in value;
/** Every VNode in a tree, in order, without calling components. */
function vnodes(value: unknown): VNode[] {
  if (Array.isArray(value)) return value.flatMap(vnodes);
  return isVNode(value) ? [value, ...vnodes(value.props.children)] : [];
}

const session = { id: "5B1E2C7A-0F3D-4C1B-9A8E-2D6F7E8A9B0C", title: "Checks" } as unknown as RemoteSessionSummary;
const limit = { reason: "usageLimit", label: "Usage limit reached", code: "rate_limit" };
function lines(overrides: Partial<RemoteMessage>, streaming = false): unknown[] {
  const message: RemoteMessage = {
    id: "3C9D8E7F-6A5B-4C3D-8E2F-1A0B9C8D7E6F", role: "error", text: "You've hit your limit", thinking: "", activities: [],
    isLocalPrivate: false, ...overrides,
  };
  return vnodes(MessageRow({ message, session, lane: "cantrip", streaming, reported: new Set() } as Parameters<typeof MessageRow>[0]))
    .filter((node) => node.type === TurnEndLine).map((node) => node.props.end);
}

describe("why a turn ended", () => {
  it("shows the host's label and nothing without one", () => {
    expect(vnodes(TurnEndLine({ end: limit }))[0].props.class).toBe("turn-end");
    expect(JSON.stringify(TurnEndLine({ end: limit }))).toContain("Usage limit reached");
    expect(JSON.stringify(TurnEndLine({ end: { reason: "solarFlare", label: "The sun did it" } }))).toContain("The sun did it");
    expect(TurnEndLine({ end: { reason: "unknown" } })).toBeNull();
    expect(TurnEndLine({})).toBeNull();
  });

  it("goes with an error and with a finished reply, never a running one", () => {
    expect(lines({ turnEnd: limit })).toEqual([limit]);
    expect(lines({ role: "assistant", text: "Checking the", turnEnd: { reason: "cancelled", label: "Stopped" } })).toEqual([{ reason: "cancelled", label: "Stopped" }]);
    expect(lines({ role: "assistant", text: "Checking the", turnEnd: limit }, true)).toEqual([]);
  });
});
