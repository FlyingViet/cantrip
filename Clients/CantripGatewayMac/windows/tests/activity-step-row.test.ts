import { describe, expect, it, vi } from "vitest";

// The kit (Spinner) listens for keys on the page when it loads.
vi.hoisted(() => {
  const noop = () => {};
  const scope = globalThis as Record<string, unknown>;
  scope.document ??= { addEventListener: noop, removeEventListener: noop, visibilityState: "visible" };
});

import type { RemoteTurnActivityEvent } from "../src/gateway/api/types";
import { ActivityEventCard, stepFailureSummary, type ActivityEventCardProps } from "../src/gateway/ui/activity/ActivityEventCard";

// MARK: A small VNode walker (no DOM): components are called with their props, like a shallow render (as in views.test.ts).

interface VNode { type: unknown; props: Record<string, unknown> & { children?: unknown } }
interface Element { tag: string; props: Record<string, unknown>; children: Node[] }
type Node = Element | string;

function isVNode(value: unknown): value is VNode {
  return typeof value === "object" && value !== null && "type" in value && "props" in value;
}

function render(value: unknown): Node[] {
  if (value == null || typeof value === "boolean") return [];
  if (Array.isArray(value)) return value.flatMap(render);
  if (typeof value === "string" || typeof value === "number") return [String(value)];
  if (!isVNode(value)) return [];
  if (typeof value.type === "function") return render((value.type as (props: unknown) => unknown)(value.props));
  const { children, ...props } = value.props;
  return [{ tag: String(value.type), props, children: render(children) }];
}

function text(nodes: Node[]): string {
  return nodes.map((node) => (typeof node === "string" ? node : text(node.children))).join("");
}

function elements(nodes: Node[]): Element[] {
  return nodes.flatMap((node) => (typeof node === "string" ? [] : [node, ...elements(node.children)]));
}

const hasClass = (name: string) => (el: Element) => String(el.props.class ?? "").split(/\s+/).includes(name);

const base = 1765500000;
const shellStep: RemoteTurnActivityEvent = {
  id: "step:a-1",
  kind: "step",
  title: "Run unit tests",
  state: "completed",
  startedAt: base,
  finishedAt: base + 20,
  timelineAt: base + 20,
  sequence: 1,
  toolName: "Shell",
  activityID: "a-1",
  detailBytes: 64,
};

/** Mirrors the inspector: open state lives outside the row, keyed per step, and survives re-renders. */
function harness(ev: RemoteTurnActivityEvent, extra: Partial<ActivityEventCardProps> = {}) {
  const open = new Set<string>();
  const draw = () => render(ActivityEventCard({
    ev,
    open: open.has(ev.id),
    detail: '{"command":"npm test"}',
    log: "Tests  42 passed (42)",
    expandable: true,
    onToggle: () => { if (open.has(ev.id)) open.delete(ev.id); else open.add(ev.id); },
    ...extra,
  }));
  return { draw, open };
}

describe("Activity step row (Input/Output collapsed by default)", () => {
  it("shows title, tool chip and Step · time · duration meta, with Input/Output hidden by default", () => {
    const { draw } = harness(shellStep);
    const nodes = draw();
    const all = text(nodes);
    expect(all).toContain("Run unit tests");
    expect(elements(nodes).filter(hasClass("insp-act-chip")).map((el) => text([el]))).toEqual(["Shell"]);
    const meta = text(elements(nodes).filter(hasClass("insp-act-meta")));
    expect(meta).toMatch(/^Step · .+ · 0:20$/);
    expect(all).not.toContain("Input");
    expect(all).not.toContain("Output");
    expect(all).not.toContain("npm test");
    expect(all).not.toContain("42 passed");
    const head = elements(nodes).find(hasClass("insp-act-head"))!;
    expect(head.props.role).toBe("button");
    expect(head.props.tabIndex).toBe(0);
    expect(head.props["aria-expanded"]).toBe(false);
  });

  it("shows Input and Output after clicking the step header, and hides them on a second click", () => {
    const { draw } = harness(shellStep);
    let head = elements(draw()).find(hasClass("insp-act-head"))!;
    (head.props.onClick as () => void)();

    let nodes = draw();
    head = elements(nodes).find(hasClass("insp-act-head"))!;
    expect(head.props["aria-expanded"]).toBe(true);
    const labels = elements(nodes).filter(hasClass("insp-act-io-label")).map((el) => text([el]));
    expect(labels).toEqual(["Input", "Output"]);
    expect(text(nodes)).toContain('{"command":"npm test"}');
    expect(text(nodes)).toContain("Tests  42 passed (42)");

    (head.props.onClick as () => void)();
    nodes = draw();
    expect(text(nodes)).not.toContain("npm test");
  });

  it("toggles from the keyboard and from the Details button", () => {
    const { draw, open } = harness(shellStep);
    const head = elements(draw()).find(hasClass("insp-act-head"))!;
    let prevented = false;
    (head.props.onKeyDown as (e: { key: string; preventDefault: () => void }) => void)({ key: "Enter", preventDefault: () => { prevented = true; } });
    expect(prevented).toBe(true);
    expect(open.has(shellStep.id)).toBe(true);

    const details = elements(draw()).find((el) => el.tag === "button" && text([el]).startsWith("Hide"))!;
    expect(details.props["aria-expanded"]).toBe(true);
    (details.props.onClick as () => void)();
    expect(open.has(shellStep.id)).toBe(false);
    const button = elements(draw()).find((el) => el.tag === "button")!;
    expect(text([button])).toBe("Details ›");
    expect(button.props["aria-expanded"]).toBe(false);
  });

  it("a failed step shows a one-line error summary without expanding", () => {
    const failed: RemoteTurnActivityEvent = { ...shellStep, id: "step:a-2", state: "failed", exitCode: 1 };
    const { draw } = harness(failed, { log: `\n   \nerror: ${"x".repeat(200)}\nsecond line` });
    const nodes = draw();
    const summary = elements(nodes).filter(hasClass("insp-act-failure")).map((el) => text([el]));
    expect(summary).toHaveLength(1);
    expect(summary[0].startsWith("error: xxx")).toBe(true);
    expect(summary[0].endsWith("…")).toBe(true);
    expect(summary[0].length).toBe(160);
    expect(text(nodes)).not.toContain("second line");
    expect(text(elements(nodes).filter(hasClass("insp-act-meta")))).toContain("exit 1");
  });

  it("reasoning steps keep their narrative visible with no Input/Output disclosure", () => {
    const reasoning: RemoteTurnActivityEvent = {
      id: "reasoning:1", kind: "reasoning", title: "Plan the fix", state: "completed",
      startedAt: base, finishedAt: base, timelineAt: base, sequence: 1, stepNumber: 1,
    };
    const nodes = render(ActivityEventCard({
      ev: reasoning, open: true, detail: "Check the failing test first.", log: "", expandable: true, onToggle: () => {},
    }));
    expect(text(nodes)).toContain("Check the failing test first.");
    const head = elements(nodes).find(hasClass("insp-act-head"))!;
    expect(head.props.role).toBeUndefined();
    expect(elements(nodes).filter(hasClass("insp-act-io-label"))).toEqual([]);
  });

  it("summarises the last error line, else the last non-empty line (same rule as iOS, Mac and web)", () => {
    expect(stepFailureSummary("Compiling\nmain.swift:3: error: missing return\n1 error generated.\n")).toBe("1 error generated.");
    expect(stepFailureSummary("\n\n  boom  \nmore\n")).toBe("more");
    expect(stepFailureSummary("{\n  fatal: not a git repository\n}")).toBe("fatal: not a git repository");
    expect(stepFailureSummary(undefined)).toBe("");
    expect(stepFailureSummary("abcdefghij", 5)).toBe("abcd…");
  });
});
