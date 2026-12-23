import { readFileSync } from "node:fs";
import { join } from "node:path";
import { beforeEach, describe, expect, it, vi } from "vitest";

vi.hoisted(() => {
  const noop = () => {};
  const scope = globalThis as Record<string, unknown>;
  Object.defineProperty(scope, "localStorage", { configurable: true, value: { getItem: () => null, setItem: noop, removeItem: noop } });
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

import type { RemoteSessionDetail } from "../src/gateway/api/types";
import * as remote from "../src/gateway/state/remote";

/** What a Mac sent for the same turn here and on another device; ClusterTwoDevicesXCTests records and checks it. */
const recorded = (name: string) => JSON.parse(readFileSync(join(__dirname, `../../../../Tests/Fixtures/cluster/${name}.json`), "utf8"));
const turn = recorded("client-turn") as Record<"local" | "remote", { before: RemoteSessionDetail; after: RemoteSessionDetail }>;
const lost = recorded("client-lost") as Record<"before" | "during" | "after", RemoteSessionDetail>;

/** What the conversation shows, without what differs between two runs (IDs and times). */
function shown(id: string) {
  const tab = remote.details.value.get(id)!;
  return {
    working: tab.isStreaming,
    messages: tab.messages.map((m) => ({ role: m.role, text: m.text, thinking: m.thinking, steps: (m.activities ?? []).map((a) => [a.title, a.toolName, a.state, a.input, a.output]) })),
  };
}

// This client reads snapshots of the tab; it has no event stream.
describe("a tab that another device runs", () => {
  beforeEach(() => { remote.details.value = new Map(); });

  it("shows the same turn as a tab that runs on the Mac itself", () => {
    const [here, there] = (["local", "remote"] as const).map((side) => {
      remote.apply(turn[side].before);
      remote.apply(turn[side].after);
      return shown(turn[side].after.id);
    });
    expect(there).toEqual(here);
    expect(here.messages.at(-1)).toMatchObject({ role: "assistant", text: "The notes say: remember app. All done.", steps: [["Read the notes", "Bash", "succeeded", expect.anything(), expect.anything()]] });
    expect(turn.remote.after.device?.name).toBe("desk-b");
    expect(turn.local.after.device).toBeUndefined();
  });

  it("keeps nothing that only a lost device had, and shows the rest once", () => {
    remote.selectedID.value = lost.before.id;
    remote.apply(lost.before);
    remote.apply(lost.during);
    const seen = shown(lost.before.id).messages.at(-1)!;
    expect(seen.steps.map((s) => s[2])).toEqual(["succeeded", "succeeded"]);
    remote.apply(lost.after);
    const after = shown(lost.before.id);
    remote.details.value = new Map();
    remote.apply(lost.after);
    expect(after).toEqual(shown(lost.before.id));
    expect(after.messages.filter((m) => m.steps.length === 2)).toEqual([]);
    expect(new Set(remote.details.value.get(lost.before.id)!.messages.map((m) => m.id)).size).toBe(lost.after.messages.length);
  });
});
