import { readFileSync } from "node:fs";
import { join } from "node:path";
import { describe, expect, it, vi } from "vitest";

// The kit (Spinner) listens for keys on the page when it loads.
vi.hoisted(() => {
  const noop = () => {};
  const scope = globalThis as Record<string, unknown>;
  scope.addEventListener ??= noop;
  scope.window ??= { addEventListener: noop, removeEventListener: noop };
  scope.document ??= { addEventListener: noop, removeEventListener: noop, visibilityState: "visible" };
});

import { missingCheckpointClose } from "../src/main/host/checkpointEngine";
import { CheckpointRowView, ReplyMarkdown } from "../src/gateway/ui/transcript/ReplyMarkdown";
import { countCheckpoints, replyPieces, type ReplyPiece } from "../src/gateway/ui/transcript/replyCheckpoints";

interface Case { name: string; reply: string; streaming: boolean; after: number; pieces: ReplyPiece[] }
const { cases } = JSON.parse(readFileSync(
  join(__dirname, "..", "..", "..", "..", "Specs", "turn-events", "reply-checkpoints.v1.json"), "utf8")) as { cases: Case[] };

interface VNode { type: unknown; props: Record<string, unknown> & { children?: unknown } }
/** Text and buttons of a hook-free component's output (icons and spinners left alone). */
function nodes(value: unknown): VNode[] {
  if (Array.isArray(value)) return value.flatMap(nodes);
  if (typeof value !== "object" || value === null || !("props" in value)) return [];
  const node = value as VNode;
  return [node, ...nodes(node.props.children)];
}

describe("checkpoints in a reply", () => {
  it.each(cases.map((item) => [item.name, item] as const))("splits as the shared fixture says: %s", (_name, item) => {
    expect(replyPieces(item.reply, item.streaming, item.after)).toEqual(item.pieces);
  });

  it("is a collapsed row that opens to the whole checkpoint, with its state for screen readers", () => {
    const piece = { part: 7, checkpoint: "Goal: a\nState: b", complete: true };
    const toggle = vi.fn();
    const closed = nodes(CheckpointRowView({ piece, writing: false, expanded: false, onToggle: toggle }));
    const button = closed.find((node) => node.type === "button")!;
    expect(button.props["aria-expanded"]).toBe("false");
    expect(closed.find((node) => node.type === "strong")!.props.children).toBe("Checkpoint, part 7");
    expect(JSON.stringify(closed)).not.toContain("State: b");
    (button.props.onClick as () => void)();
    expect(toggle).toHaveBeenCalledTimes(1);
    const open = nodes(CheckpointRowView({ piece, writing: false, expanded: true, onToggle: toggle }));
    expect(open.find((node) => node.type === "button")!.props["aria-expanded"]).toBe("true");
    expect(open.some((node) => node.props.children === piece.checkpoint)).toBe(true);
  });

  it("never hands the raw block to Markdown, also while it is being written", () => {
    const reply = "Stopping here.\n\n```cantrip-checkpoint\nGoal: ship";
    const parts = nodes(ReplyMarkdown({ text: reply, streaming: true, checkpointsBefore: 2 }));
    expect(parts.filter((node) => "text" in node.props).map((node) => node.props.text)).toEqual(["Stopping here."]);
    expect(parts.filter((node) => "piece" in node.props).map((node) => [node.props.piece, node.props.writing]))
      .toEqual([[{ part: 3, checkpoint: "Goal: ship", complete: false }, true]]);
  });

  it("closes a fence the agent left open, so the rest of the turn stays outside the checkpoint", () => {
    const open = "A\n\n```cantrip-checkpoint\nGoal: a";
    const next = `${open}${missingCheckpointClose(open)}\n\nThe answer.`;
    expect(replyPieces(next).at(-1)).toEqual({ text: "The answer." });
    expect(missingCheckpointClose(next)).toBe("");
    expect(missingCheckpointClose("```bash\nls")).toBe("");
    expect(countCheckpoints(next)).toBe(1);
  });
});
