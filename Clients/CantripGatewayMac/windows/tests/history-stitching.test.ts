import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it, vi } from "vitest";

vi.hoisted(() => {
  const noop = () => {};
  const scope = globalThis as Record<string, unknown>;
  const stored = new Map<string, string>();
  Object.defineProperty(scope, "localStorage", {
    configurable: true,
    value: {
      getItem: (key: string) => stored.get(key) ?? null,
      setItem: (key: string, value: string) => void stored.set(key, value),
      removeItem: (key: string) => void stored.delete(key),
    },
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

import type { RemoteMessage, RemoteSessionDetail } from "../src/gateway/api/types";
import * as remote from "../src/gateway/state/remote";
import type { HostBackendRuntime } from "../src/main/host/backends";
import { HostBackendMonitor } from "../src/main/host/cliDiscovery";
import { HostConfigStore } from "../src/main/host/hostConfig";
import { AgentPolicyStore, CantripHookEngine } from "../src/main/host/policyAndHooks";
import { HostSession } from "../src/main/host/sessionManager";

const TAB_ID = "88888888-8888-4888-8888-888888888888";

function msg(id: string, role: "user" | "assistant", text: string): RemoteMessage {
  return { id, role, text, thinking: "", activities: [], isLocalPrivate: false };
}

function detail(overrides: Partial<RemoteSessionDetail> & { messages: RemoteMessage[] }): RemoteSessionDetail {
  return {
    id: TAB_ID,
    title: "Heavy Tab",
    workdir: "/tmp/project",
    isStreaming: false,
    canResume: false,
    councilMode: false,
    queuedCount: 0,
    isLocked: false,
    supportsPagedHistory: true,
    queued: [],
    historyStartID: "u1",
    hasOlderMessages: false,
    ...overrides,
  };
}

describe("History stitching & keepsShownMessages parity (Windows Gateway + local host)", () => {
  afterEach(() => {
    remote.selectedID.value = null;
    remote.details.value = new Map();
  });

  it("stitches via previousMessageID when a >128KB reply causes the host to return only [U_new, A_new]", () => {
    remote.selectedID.value = TAB_ID;
    const u1 = msg("u1", "user", "Turn 1");
    const a1 = msg("a1", "assistant", "Reply 1");
    const u2 = msg("u2", "user", "Turn 2");
    const a2Huge = msg("a2", "assistant", "Huge 800KB reply");
    const u3 = msg("u3", "user", "Turn 3");
    const a3 = msg("a3", "assistant", "Reply 3");

    remote.apply(detail({ messages: [u1, a1, u2, a2Huge], historyStartID: "u1", hasOlderMessages: false }));
    expect(remote.details.value.get(TAB_ID)?.messages.map((m) => m.id)).toEqual(["u1", "a1", "u2", "a2"]);

    // Host dropped [u1, a1, u2, a2Huge] under recentPageBytes and returned only [u3, a3] + previousMessageID="a2".
    remote.apply(detail({
      messages: [u3, a3],
      historyStartID: "u1",
      hasOlderMessages: true,
      previousMessageID: "a2",
    }));

    const merged = remote.details.value.get(TAB_ID);
    expect(merged?.messages.map((m) => m.id)).toEqual(["u1", "a1", "u2", "a2", "u3", "a3"]);
    expect(merged?.hasOlderMessages).toBe(false);
  });

  it("preserves Exchange 1 when sending a 4th exchange in the open tab without scrolling up first", () => {
    remote.selectedID.value = TAB_ID;
    const exchanges = [1, 2, 3, 4].flatMap((n) => [
      msg(`u${n}`, "user", `Prompt ${n}`),
      msg(`a${n}`, "assistant", `Answer ${n}`),
    ]);

    // First 3 exchanges visible in the open tab (never scrolled up, so `expanded` is empty).
    remote.apply(detail({ messages: exchanges.slice(0, 6), historyStartID: "u1", hasOlderMessages: false }));
    expect(remote.details.value.get(TAB_ID)?.messages.map((m) => m.id)).toEqual(["u1", "a1", "u2", "a2", "u3", "a3"]);

    // User sends a 4th exchange; host returns the newest 3 exchanges [u2..a4].
    remote.apply(detail({
      messages: exchanges.slice(2, 8),
      historyStartID: "u1",
      hasOlderMessages: true,
      previousMessageID: "a1",
    }));

    const afterFourth = remote.details.value.get(TAB_ID);
    expect(afterFourth?.messages.map((m) => m.id)).toEqual(["u1", "a1", "u2", "a2", "u3", "a3", "u4", "a4"]);
    expect(afterFourth?.hasOlderMessages).toBe(false);
  });

  it("retains the surviving suffix when host rolling cap shifts historyStartID forward", () => {
    remote.selectedID.value = TAB_ID;
    const msgs = [
      msg("u1", "user", "Oldest"),
      msg("a1", "assistant", "Oldest reply"),
      msg("u2", "user", "Second"),
      msg("a2", "assistant", "Second reply"),
      msg("u3", "user", "Third"),
      msg("a3", "assistant", "Third reply"),
    ];
    remote.apply(detail({ messages: msgs.slice(0, 4), historyStartID: "u1", hasOlderMessages: false }));

    // Host evicted [u1, a1] (historyStartID -> "u2") while returning [u3, a3] with previousMessageID="a2".
    remote.apply(detail({
      messages: msgs.slice(4, 6),
      historyStartID: "u2",
      hasOlderMessages: true,
      previousMessageID: "a2",
    }));

    expect(remote.details.value.get(TAB_ID)?.messages.map((m) => m.id)).toEqual(["u2", "a2", "u3", "a3"]);
    expect(remote.details.value.get(TAB_ID)?.hasOlderMessages).toBe(false);

    // Genuine reset clears prior transcript cleanly.
    remote.apply(detail({ messages: [msg("fresh", "user", "Reset")], historyStartID: "fresh", hasOlderMessages: false }));
    expect(remote.details.value.get(TAB_ID)?.messages.map((m) => m.id)).toEqual(["fresh"]);
  });

  it("emits previousMessageID from local HostSession.detail() when slicing recentExchanges", () => {
    const dir = mkdtempSync(join(tmpdir(), "cantrip-hist-prev-"));
    try {
      const configStore = new HostConfigStore(join(dir, "config.json"), {
        isEncryptionAvailable: () => true,
        encryptString: (text: string) => Buffer.from(text, "utf8"),
        decryptString: (data: Buffer) => data.toString("utf8"),
      });
      const policyStore = new AgentPolicyStore(dir);
      const hookEngine = new CantripHookEngine(dir);
      const backendRuntime = {
        detectBackends: () => [],
        startRun: () => ({ cancel() {} }),
      } as unknown as HostBackendRuntime;
      const monitor = new HostBackendMonitor(dir);
      const session = new HostSession(
        {
          id: TAB_ID,
          title: "Local Tab",
          workdir: dir,
          backend: "copilot",
          model: "gpt-5",
          createdAt: Date.now(),
          updatedAt: Date.now(),
        },
        dir,
        configStore,
        policyStore,
        hookEngine,
        backendRuntime,
        monitor,
        () => {},
      );
      for (let i = 1; i <= 4; i++) {
        session.messages.push(
          { id: `u${i}`, role: "user", text: `Q${i}`, thinking: "", activities: [] },
          { id: `a${i}`, role: "assistant", text: `A${i}`, thinking: "", activities: [] },
        );
      }
      const full = session.detail({ recentExchanges: 4 });
      expect(full.previousMessageID).toBeUndefined();
      expect(full.hasOlderMessages).toBe(false);

      const sliced = session.detail({ recentExchanges: 3 });
      expect((sliced.messages as { id: string }[]).map((m) => m.id)).toEqual(["u2", "a2", "u3", "a3", "u4", "a4"]);
      expect(sliced.previousMessageID).toBe("a1");
      expect(sliced.hasOlderMessages).toBe(true);
      session.dispose();
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });
});
