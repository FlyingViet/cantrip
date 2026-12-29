import { beforeEach, describe, expect, it, vi } from "vitest";

// The sheet touches the page and the preload bridge when it loads.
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

import type { AgentWindow, RemoteSessionSummary, SpecialistAgent } from "../src/gateway/api/types";
import { agents } from "../src/gateway/state/agentsAndSpaces";
import * as nav from "../src/gateway/state/nav";
import * as remote from "../src/gateway/state/remote";
import { AgentWindowCard, openAgentWindowTab } from "../src/gateway/ui/sheets/AgentWindowsSheet";
import { INVALID_RESPONSE, agentWindowName, agentWindowPictureURL, agentWindowsEmpty, agentWindowsLabel } from "../src/gateway/ui/sheets/sheetLogic";
import { homeMoreMenu } from "../src/gateway/ui/Toolbar";

interface VNode { type: unknown; props: Record<string, unknown> & { children?: unknown } }
interface Element { tag: string; props: Record<string, unknown>; children: Node[] }
type Node = Element | string;

function render(value: unknown): Node[] {
  if (value == null || typeof value === "boolean") return [];
  if (Array.isArray(value)) return value.flatMap(render);
  if (typeof value === "string" || typeof value === "number") return [String(value)];
  const node = value as VNode;
  if (typeof node.type === "function") return render((node.type as (props: unknown) => unknown)(node.props));
  const { children, ...props } = node.props;
  return [{ tag: String(node.type), props, children: render(children) }];
}
const text = (nodes: Node[]): string => nodes.map((node) => (typeof node === "string" ? node : text(node.children))).join(" ");
const elements = (nodes: Node[]): Element[] => nodes.flatMap((node) => (typeof node === "string" ? [] : [node, ...elements(node.children)]));

const notes: AgentWindow = {
  id: "11111111-1111-4111-8111-111111111111", app: "Notes", title: "Packing list", tabID: "33333333-3333-4333-8333-333333333333",
  tab: "Trip", activity: "Reading the window", waiting: false, shared: false,
};

function card(change: Partial<AgentWindow> = {}, props: { picture?: string; problem?: string; busy?: boolean } = {}) {
  const pressed: string[] = [];
  const nodes = render(AgentWindowCard({
    window: { ...notes, ...change }, large: false, busy: props.busy ?? false, picture: props.picture, problem: props.problem,
    onFocus: () => pressed.push("focus"), onShow: () => pressed.push("show"), onOpenTab: () => pressed.push("tab"), onStop: () => pressed.push("stop"),
  }));
  const button = (label: string) => elements(nodes).find((node) => node.tag === "button" && text(node.children) === label);
  return { nodes, pressed, button };
}

describe("a background window's card", () => {
  it("names the app, its window, the tab and what the agent is doing", () => {
    const { nodes, button, pressed } = card();
    for (const words of ["Notes — Packing list", "Trip", "Reading the window"]) expect(text(nodes)).toContain(words);
    for (const label of ["Open Tab", "Show on Mac", "Stop"]) (button(label)?.props.onClick as () => void)();
    expect(pressed).toEqual(["tab", "show", "stop"]);
  });

  it("points at the tab while the agent waits for an answer, and says when the window is the user's own", () => {
    const { nodes, button } = card({ waiting: true, shared: true, activity: "Waiting for your answer" });
    expect(button("Answer in Tab")).toBeDefined();
    expect(text(nodes)).toContain("your own window");
  });

  it("keeps the last picture under the reason there is no new one", () => {
    const { nodes } = card({}, { picture: "data:image/jpeg;base64,/9j/AA==", problem: "This window has no picture right now." });
    expect(elements(nodes).find((node) => node.tag === "img")?.props.class).toBe("old");
    expect(text(nodes)).toContain("no picture right now");
  });
});

describe("background windows", () => {
  beforeEach(() => { nav.sheet.value = null; });

  it("opens the tab, agent or Home chat that has the window", () => {
    remote.homeSummary.value = { id: "home" } as RemoteSessionSummary;
    agents.value = [{ id: "agent" } as SpecialistAgent];
    openAgentWindowTab("tab");
    expect(nav.openTabID.value).toBe("tab");
    openAgentWindowTab("home");
    expect([nav.openTabID.value, nav.openAgentID.value]).toEqual([null, null]);
    agents.value = [];
  });

  it("is in the More menu", () => {
    remote.listed.value = true;
    const entry = homeMoreMenu().find((item) => "label" in item && item.label === "Background Windows") as { onSelect: () => void } | undefined;
    entry?.onSelect();
    expect(nav.sheet.value).toEqual({ kind: "agentWindows" });
  });

  it("shows only JPEG pictures", () => {
    expect(agentWindowPictureURL({ jpeg: "/9j/AA==", width: 1, height: 1 })).toBe("data:image/jpeg;base64,/9j/AA==");
    for (const jpeg of ["PHN2Zz4=", "/9j/\" onerror=", ""]) {
      expect(() => agentWindowPictureURL({ jpeg, width: 1, height: 1 })).toThrow(INVALID_RESPONSE);
    }
  });

  it("words names, counts and the empty screen as the Mac app does", () => {
    expect(agentWindowName({ app: "Calculator", title: "Calculator" })).toBe("Calculator");
    expect([agentWindowsLabel(1), agentWindowsLabel(2)]).toEqual(["1 background window", "2 background windows"]);
    expect(agentWindowsEmpty(false).text).toContain("only be turned on there");
  });
});
