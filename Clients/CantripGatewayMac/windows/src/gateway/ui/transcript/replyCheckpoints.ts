// Context checkpoints inside a reply: the text and the collapsed "Checkpoint, part N" rows, split as the
// Mac does (Sources/Cantrip/ReplyCheckpoints.swift). Display only: message.text keeps the raw block. Both
// run Specs/turn-events/reply-checkpoints.v1.json.

const FENCE = "cantrip-checkpoint";

export interface ReplyCheckpoint {
  /** Counted from 1 in reply order: the part of the turn this checkpoint ended. */
  part: number;
  /** The block without its fence lines. */
  checkpoint: string;
  /** False while the closing fence hasn't been written. */
  complete: boolean;
}

export type ReplyPiece = { text: string } | ReplyCheckpoint;

const opens = (line: string): boolean => line.startsWith("```") && line.slice(3).trim() === FENCE;
const pending = (line: string): boolean => line !== "" && `\`\`\`${FENCE}`.startsWith(line);

/**
 * `after`: checkpoints earlier in the same reply, so numbers carry on. `streaming` holds back a last
 * line that may still become an opening fence.
 */
export function replyPieces(text: string, streaming = false, after = 0): ReplyPiece[] {
  if (!text.includes(FENCE) && !(streaming && pending(text.slice(text.lastIndexOf("\n") + 1).trim()))) return [{ text }];
  const pieces: ReplyPiece[] = [];
  const lines = text.split("\n");
  let prose: string[] = [];
  let body: string[] | null = null;
  // A longer fence around a quoted example of the format.
  let quote: { mark: string; count: number } | null = null;
  let part = after;
  const flush = () => {
    const joined = prose.join("\n").replace(/^[\r\n]+|[\r\n]+$/g, "");
    if (joined.trim()) pieces.push({ text: joined });
    prose = [];
  };
  const finish = (block: string[], complete: boolean) => {
    part += 1;
    pieces.push({ part, checkpoint: block.join("\n").trim(), complete });
  };
  for (const [index, line] of lines.entries()) {
    const trimmed = line.trim();
    if (body) {
      if (trimmed === "```") {
        finish(body, true);
        body = null;
      } else if (opens(trimmed)) {
        // The one before was never closed.
        finish(body, false);
        body = [];
      } else body.push(line);
      continue;
    }
    if (quote) {
      const { mark, count } = quote;
      if (trimmed.length >= count && [...trimmed].every((c) => c === mark)) quote = null;
      prose.push(line);
      continue;
    }
    if (opens(trimmed)) {
      flush();
      body = [];
      continue;
    }
    if (streaming && index === lines.length - 1 && pending(trimmed)) continue;
    const fence = trimmed.match(/^(?:`{4,}|~{3,})/)?.[0];
    if (fence) quote = { mark: fence[0], count: fence.length };
    prose.push(line);
  }
  if (body) finish(body, false);
  flush();
  return pieces;
}

export function countCheckpoints(text: string): number {
  return replyPieces(text).filter((piece) => "part" in piece).length;
}

export function checkpointTitle(part: number): string {
  return `Checkpoint, part ${part}`;
}
