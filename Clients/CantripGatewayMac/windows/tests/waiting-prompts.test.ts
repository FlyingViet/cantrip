// The Live pane lists every prompt that waits for the user with its chat card, and an answer there is the chat's own.
import { h, render, type ComponentChild } from "preact";
import { beforeEach, describe, expect, it, vi } from "vitest";

/** As much of a page as Preact needs to draw the pane and a test needs to press its buttons. */
const page = vi.hoisted(() => {
  class FakeNode {
    parentNode: FakeNode | null = null;
    childNodes: FakeNode[] = [];
    attributes: { name: string; value: string }[] = [];
    listeners: Record<string, (event: unknown) => void> = {};
    style: Record<string, unknown> = { setProperty() {} };
    data = "";
    disabled = false;
    ownerSVGElement = undefined;
    constructor(readonly nodeType: number, readonly localName: string) {}
    get nodeName() { return this.localName; }
    get firstChild() { return this.childNodes[0] ?? null; }
    get nextSibling() { const all = this.parentNode?.childNodes ?? []; return all[all.indexOf(this) + 1] ?? null; }
    get textContent(): string { return this.nodeType === 3 ? this.data : this.childNodes.map((node) => node.textContent).join(""); }
    insertBefore(node: FakeNode, before: FakeNode | null) {
      node.remove();
      node.parentNode = this;
      const at = before ? this.childNodes.indexOf(before) : -1;
      this.childNodes.splice(at < 0 ? this.childNodes.length : at, 0, node);
      return node;
    }
    appendChild(node: FakeNode) { return this.insertBefore(node, null); }
    removeChild(node: FakeNode) { this.childNodes = this.childNodes.filter((child) => child !== node); node.parentNode = null; return node; }
    contains(node: FakeNode | null): boolean { return node !== null && (node === this || this.contains(node.parentNode)); }
    remove() { this.parentNode?.removeChild(this); }
    setAttribute(name: string, value: string) { this.removeAttribute(name); this.attributes.push({ name, value: String(value) }); }
    removeAttribute(name: string) { this.attributes = this.attributes.filter((attribute) => attribute.name !== name); }
    getAttribute(name: string) { return this.attributes.find((attribute) => attribute.name === name)?.value ?? null; }
    addEventListener(name: string, listener: (event: unknown) => void) { this.listeners[name.toLowerCase()] = listener; }
    removeEventListener(name: string) { delete this.listeners[name.toLowerCase()]; }
    querySelector() { return null; }
    querySelectorAll() { return []; }
    focus() {}
    all(): FakeNode[] { return this.childNodes.flatMap((node) => [node, ...node.all()]); }
    button(label: string) { return this.all().find((node) => node.localName === "button" && node.textContent.trim() === label); }
    press(label: string) {
      const button = this.button(label);
      if (!button) throw new Error(`No button "${label}" in: ${this.textContent}`);
      if (button.disabled) throw new Error(`"${label}" is off`);
      button.listeners.click.call(button, { type: "click", currentTarget: button, target: button, preventDefault() {}, stopPropagation() {} });
    }
  }
  const noop = () => {};
  const scope = globalThis as Record<string, unknown>;
  Object.defineProperty(scope, "localStorage", { configurable: true, value: { getItem: () => null, setItem: noop, removeItem: noop } });
  scope.document = {
    addEventListener: noop, removeEventListener: noop, visibilityState: "visible", activeElement: null,
    createElement: (name: string) => new FakeNode(1, name), createElementNS: (_: string, name: string) => new FakeNode(1, name),
    createTextNode: (data: string) => Object.assign(new FakeNode(3, "#text"), { data }),
  };
  scope.window = scope;
  scope.addEventListener = noop;
  scope.removeEventListener = noop;
  scope.requestAnimationFrame = (callback: () => void) => setTimeout(callback, 0);
  scope.cancelAnimationFrame = clearTimeout;
  return { FakeNode };
});
vi.mock("../src/gateway/bridge", () => ({
  bridge: {
    key: "gateway-key", version: "test", platform: "win32", server: "", focused: true,
    status: { connected: true, route: "", message: "", server: "" },
    notifyApproval() {}, openSettings() {}, openExternal() {}, showLog() {}, onStatus() {}, onCommand() {}, onActive() {},
  },
  isWindows: true, primaryKeyLabel: "Ctrl+", shortcut: (keys: string) => keys,
}));
vi.mock("../src/gateway/api/client", async (importOriginal) => ({
  ...(await importOriginal<typeof import("../src/gateway/api/client")>()), api: vi.fn(),
}));
vi.mock("../src/gateway/ui/kit", async (importOriginal) => ({
  ...(await importOriginal<typeof import("../src/gateway/ui/kit")>()), confirmDialog: async () => true,
}));

import { api } from "../src/gateway/api/client";
import type { InputRequest, RemoteChildResult, RemoteSessionSummary, WaitingPrompt } from "../src/gateway/api/types";
import { openPrompts, refreshApprovals, resetApprovals } from "../src/gateway/state/approvals";
import * as remote from "../src/gateway/state/remote";
import { ApprovalsSection, inspectorAttentionCount } from "../src/gateway/ui/inspector/InspectorPane";
import { ChildResultCard } from "../src/gateway/ui/transcript/ChildTabs";
import { InputTranscript, QuestionPanel } from "../src/gateway/ui/transcript/Inputs";

const ask = (id: string, kind: string, title: string, more: Partial<InputRequest> = {}): InputRequest => ({
  id, kind, title, source: "Agent", detail: "", choices: [], allowsFreeform: false, expiresAt: Date.now() / 1000 + 600, ...more,
} as InputRequest);
const question = ask("q1", "question", "Which color?", { choices: ["Blue", "Red"] });
const permission = ask("p1", "approval", "Run make test?");
const child = { id: "c1", state: "finished", title: "Fix the build", prompt: "Fix it", branch: "child/fix", statusLine: "Finished", updatedAt: 1, actions: ["open", "retry", "discard"] } as unknown as RemoteChildResult;
const from = { sessionID: "asks", originTitle: "Asking tab" };
let prompts: unknown[] | undefined, revision = 0, keeps = false, sent: [string, unknown][];
const apiMock = vi.mocked(api);
const settle = () => new Promise((resolve) => setTimeout(resolve, 20));
const answered = (id: string) => { prompts = prompts?.filter((prompt) => (prompt as WaitingPrompt).id !== id); revision++; };
const read = () => refreshApprovals(`r${revision}`);
function draw(node: ComponentChild) {
  const root = new page.FakeNode(1, "div");
  render(node, root as unknown as Element);
  return root;
}
const live = () => draw(h(ApprovalsSection, {}));

describe("waiting prompts in Live", () => {
  beforeEach(() => {
    resetApprovals();
    revision = 1;
    sent = [];
    keeps = false;
    prompts = [{ id: "q1", type: "input", ...from, input: question }, { id: "p1", type: "input", ...from, input: permission },
      { id: "c1", type: "child", ...from, child }, { id: "x1", type: "later-kind", ...from }];
    remote.connection.value = { ...remote.connection.value, state: "connected" };
    remote.sessions.value = [{ id: "asks", title: "Asking tab", pendingInputCount: 2, pendingInputs: [question, permission] } as unknown as RemoteSessionSummary];
    apiMock.mockReset();
    apiMock.mockImplementation(async (path: string, options?: { method?: string; body?: unknown }) => {
      if (path === "/api/v1/actions/open") return { actions: [], prompts, revision: `r${revision}` } as never;
      if (options?.method === "POST") {
        sent.push([path, options.body]);
        if (!keeps) answered(/(?:input|children)\/([^/]+)/.exec(path)![1]);
        return { accepted: true, session: remote.sessions.value[0] } as never;
      }
      if (path.split("?")[0] === "/api/v1/sessions") return { sessions: remote.sessions.value, approvalsRevision: `r${revision}` } as never;
      if (path.startsWith("/api/v1/sessions/asks")) return { session: remote.sessions.value[0] } as never;
      return {} as never;
    });
  });

  it("shows a question, a permission ask and a child tab's action, each gone after its answer", async () => {
    await read();
    expect(openPrompts.value.map((prompt) => prompt.id)).toEqual(["q1", "p1", "c1"]); // a kind it can't draw is left out
    expect(inspectorAttentionCount()).toBe(3); // the tab's own count isn't added again
    let pane = live();
    expect(pane.textContent).toContain("Waiting for you3");
    expect(["Which color?", "Run make test?", "Fix the build"].map((title) => pane.textContent.indexOf(title)).every((at, i, all) => at >= 0 && (i === 0 || at > all[i - 1]))).toBe(true);

    pane.press("Blue");
    await settle();
    await read();
    pane = live();
    expect(pane.button("Blue")).toBeUndefined();
    expect(pane.button("Approve once")).toBeDefined();

    answered("p1"); // on another device
    await read();
    pane = live();
    expect(pane.button("Approve once")).toBeUndefined();

    pane.press("Discard");
    await settle();
    await read();
    expect(live().childNodes).toEqual([]);
    expect(sent.map(([path]) => path)).toEqual(["/api/v1/sessions/asks/input/q1", "/api/v1/sessions/asks/children/c1/discard"]);
  });

  it("sends from Live what the chat sends", async () => {
    keeps = true; // both cards stay up, to press the same button in each
    await read();
    const session = remote.sessions.value[0];
    const press = async (root: InstanceType<typeof page.FakeNode>, label: string) => { sent = []; root.press(label); await settle(); return sent; };
    const chatQuestion = draw(h(QuestionPanel, { session, question, busy: false, maxHeight: 400 })), chatCards = draw(h(InputTranscript, { session }));
    const chatChild = draw(h(ChildResultCard, { parentID: "asks", child }));
    const pane = live();
    for (const [label, chat] of [["Blue", chatQuestion], ["Approve once", chatCards], ["Deny", chatCards], ["Discard", chatChild], ["Try Again", chatChild]] as const) {
      const here = await press(pane, label);
      expect(here).toHaveLength(1);
      expect(here).toEqual(await press(chat, label));
    }
  });

  it("lists nothing for an older Mac, whose tabs keep their count", async () => {
    prompts = undefined;
    await read();
    expect(openPrompts.value).toEqual([]);
    expect(inspectorAttentionCount()).toBe(2);
  });
});
