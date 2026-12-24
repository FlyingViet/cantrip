/**
 * Context checkpoints for long turns, as on the macOS host (`Sources/Cantrip/ContextCheckpoint.swift`).
 *
 * A long autonomous turn sends its whole context again with every model call. The engine cuts it
 * into segments at a ceiling: the host asks the agent, between tool calls, for a compact
 * checkpoint, then continues the same run in a new backend session that holds the checkpoint
 * and the original request.
 *
 * The engine reads normalized turn events (`turnEvents.ts`) and answers each with decisions for
 * the host. Nothing here knows a backend. `tests/checkpoint-contract.test.ts` replays the shared
 * fixtures in `Specs/turn-events/fixtures/`, which the Swift engine replays too.
 */
import type { BackendTurnCapabilities, CarryOnReason, CheckpointDecision, CheckpointReason, TurnEvent } from "./turnEvents";
import { supportsCheckpoints } from "./turnEvents";

export interface CheckpointPolicy {
  enabled: boolean;
  /** Tokens in the root agent's latest model call at which a long segment is checkpointed. */
  contextTokens: number;
  /** A segment with fewer tool calls is never checkpointed. */
  minToolCalls: number;
  /** Backstops for a segment whose context stays under `contextTokens`, applied from `floorTokens` up. */
  toolCalls: number;
  inputTokens: number;
  wallSeconds: number;
  floorTokens: number;
  /** Tool calls between two requests in one segment. */
  retrySpacing: number;
  maxRequestsPerSegment: number;
  /** The tab waits to move to another device: asked at the next step, whatever the context holds. */
  moving: boolean;
}

export const DEFAULT_CHECKPOINT_POLICY: CheckpointPolicy = {
  enabled: true,
  contextTokens: 180_000,
  minToolCalls: 25,
  toolCalls: 150,
  inputTokens: 40_000_000,
  wallSeconds: 3600,
  floorTokens: 100_000,
  retrySpacing: 20,
  maxRequestsPerSegment: 3,
  moving: false,
};

/**
 * The policy this host runs with: the defaults, or `CANTRIP_CONTEXT_CHECKPOINTS=0` to switch
 * checkpoints off, `CANTRIP_CHECKPOINT_CONTEXT_TOKENS` (40,000 to 900,000) and
 * `CANTRIP_CHECKPOINT_MIN_TOOL_CALLS` (5 to 500), the ranges the macOS host accepts. A value
 * outside its range is ignored.
 */
export function checkpointPolicyFromEnvironment(env: Record<string, string | undefined> = process.env): Partial<CheckpointPolicy> {
  const policy: Partial<CheckpointPolicy> = {};
  const number = (name: string, low: number, high: number): number | undefined => {
    const raw = env[name];
    if (raw === undefined || !/^\d+$/.test(raw.trim())) return undefined;
    const value = Number(raw.trim());
    return value >= low && value <= high ? value : undefined;
  };
  const off = (env.CANTRIP_CONTEXT_CHECKPOINTS ?? "").trim().toLowerCase();
  if (off === "0" || off === "off" || off === "false") policy.enabled = false;
  const contextTokens = number("CANTRIP_CHECKPOINT_CONTEXT_TOKENS", 40_000, 900_000);
  if (contextTokens !== undefined) policy.contextTokens = contextTokens;
  const minToolCalls = number("CANTRIP_CHECKPOINT_MIN_TOOL_CALLS", 5, 500);
  if (minToolCalls !== undefined) policy.minToolCalls = minToolCalls;
  return policy;
}

/** One segment of a checkpointed turn, as the run journal keeps it: counts only. */
export interface CheckpointSegmentRecord {
  index: number;
  toolCalls: number;
  modelCalls: number;
  inputTokens: number;
  firstContextTokens: number | null;
  peakContextTokens: number | null;
  wallMS: number;
  /** Why the segment ended in a checkpoint; null for the segment the turn finished in. */
  endedBy: CheckpointReason | null;
  /** Present when a context size in the segment was estimated by the host. */
  estimated?: true;
}

export const CHECKPOINT_FENCE = "cantrip-checkpoint";
export const CHECKPOINT_TOOL_NAME = "Cantrip checkpoint";
export const CHECKPOINT_SECTIONS = ["Goal", "State", "Open waits", "Next steps", "Evidence", "Workspace", "Unresolved"];
export const CHECKPOINT_REQUIRED = CHECKPOINT_SECTIONS.slice(0, 4);
export const CHECKPOINT_ORIGINAL_LIMIT = 48_000;
/** The size the agent is asked to keep a checkpoint under. A request, never a cut. */
export const CHECKPOINT_NOTE_TARGET = "8,000";

export const CHECKPOINT_REASON_PHRASES: Record<CheckpointReason, string> = {
  context: "its context has grown large",
  toolCalls: "it has run many steps on one context",
  inputTokens: "it has re-sent its context many times",
  wallTime: "it has run a long time on one context",
  move: "this tab is about to move to another device",
};

export const CHECKPOINT_CARRY_ON_PHRASES: Record<CarryOnReason, string> = {
  incomplete: "the checkpoint was incomplete",
  lease: "this tab holds a lease",
  backgroundWork: "background work is still running",
};

export const CONTEXT_ESTIMATE = { overheadTokens: 20_000, charactersPerToken: 4 };

/** The context size of a backend that reports none per call. */
export function estimateContextTokens(characters: number): number {
  const per = CONTEXT_ESTIMATE.charactersPerToken;
  return CONTEXT_ESTIMATE.overheadTokens + Math.floor((Math.max(0, characters) + per - 1) / per);
}

export type ParsedCheckpoint =
  | { kind: "none" }
  | { kind: "incomplete"; missing: string[] }
  | { kind: "valid"; text: string; sections: Record<string, string> };

function trimSpaces(text: string): string {
  return text.replace(/^[ \t]+|[ \t]+$/g, "");
}

function trimSpacesAndNewlines(text: string): string {
  return text.replace(/^[ \t\n\r]+|[ \t\n\r]+$/g, "");
}

/** The last checkpoint block in `reply`. */
export function parseCheckpoint(reply: string): ParsedCheckpoint {
  const lines = reply.split("\n");
  let open = -1;
  lines.forEach((line, index) => {
    const stripped = trimSpaces(line);
    if (stripped.startsWith("```") && trimSpaces(stripped.slice(3)) === CHECKPOINT_FENCE) open = index;
  });
  if (open < 0) return { kind: "none" };
  let close = lines.length;
  for (let index = open + 1; index < lines.length; index++) {
    if (trimSpaces(lines[index]) === "```") {
      close = index;
      break;
    }
  }
  const body = lines.slice(open + 1, close);
  const found: Record<string, string> = {};
  let current: string | null = null;
  for (const line of body) {
    const stripped = trimSpaces(line);
    const name = CHECKPOINT_SECTIONS.find(
      (section) => stripped.length > section.length && stripped.toLowerCase().startsWith(`${section.toLowerCase()}:`),
    );
    if (name) {
      current = name;
      found[name] = trimSpaces(stripped.slice(name.length + 1));
    } else if (current) {
      found[current] = `${found[current]}\n${line}`;
    }
  }
  for (const name of Object.keys(found)) found[name] = trimSpacesAndNewlines(found[name]);
  const missing = CHECKPOINT_REQUIRED.filter((name) => !found[name]);
  if (missing.length) return { kind: "incomplete", missing };
  return { kind: "valid", text: trimSpacesAndNewlines(body.join("\n")), sections: found };
}

/**
 * What to append when a reply goes on after a checkpoint whose closing fence was left out; without it,
 * clients show everything written later as part of that checkpoint.
 */
export function missingCheckpointClose(reply: string): string {
  let open = false;
  for (const line of reply.split("\n")) {
    const stripped = trimSpacesAndNewlines(line);
    if (stripped.startsWith("```") && trimSpaces(stripped.slice(3)) === CHECKPOINT_FENCE) open = true;
    else if (stripped === "```") open = false;
  }
  if (!open) return "";
  return reply.endsWith("\n") ? "```" : "\n```";
}

export function checkpointRequestNote(reason: CheckpointReason): string {
  return [
    `(Cantrip checkpoint: a note from Cantrip, not the user. This turn is long and ${CHECKPOINT_REASON_PHRASES[reason]}; `
      + "every further step sends all of it again. Finish the step you are on and start nothing new. "
      + "Then write a checkpoint as the last thing in your reply and end your turn. Cantrip continues "
      + "this same task at once in a fresh context that holds only the original request and your "
      + "checkpoint, so whatever you leave out is lost. Don't wait for anything, don't ask the user "
      + "anything, and don't start a background agent or command before you stop; if one is still "
      + "running, let it finish first.",
    "",
    `Every later step sends the checkpoint again too, so keep it short: under about ${CHECKPOINT_NOTE_TARGET} characters. `
      + "The new context can open files. What is already in a file, a commit or a log (your notes, "
      + "results, plans) stays there: give its path or hash and a line on what it holds, and don't "
      + "copy it. The original request is sent again in full, so don't restate it. Finished work "
      + "needs a line each. Write out in full only what is written nowhere else and the next steps "
      + "need: constraints the user added, IDs of open waits, decisions, numbers you have not noted.",
    "",
    "Write exactly this block, each part on its own line or lines:",
    "",
    `\`\`\`${CHECKPOINT_FENCE}`,
    "Goal: the goal in a sentence or two, and every constraint or decision that is not in the original request",
    "State: what is finished and verified, and what is half done (files, commits, branches)",
    "Open waits: every wait, scheduled step, background job, watcher or lease still open, with "
      + "its ID or title and what to do when it ends; \"none\" if there are none",
    "Next steps: the steps that remain, in order, starting with the very next one",
    "Evidence: results worth keeping: commands and their outcomes, measurements, commit hashes, "
      + "paths of logs and artifacts",
    "Workspace: the folder, git branch and worktree you work in, uncommitted changes, and "
      + "anything you must not touch",
    "Unresolved: findings, failures and open questions not settled yet; \"none\" if there are none",
    "```",
    "",
    "If the whole task is already finished, ignore this note and give your final answer.)",
  ].join("\n");
}

export function checkpointRepairPrompt(missing: string[]): string {
  return `(Cantrip checkpoint: your checkpoint is missing ${missing.join(", ")}. Nothing was `
    + `switched yet. Write the whole \`\`\`${CHECKPOINT_FENCE} block again with every part filled in, as the last `
    + "thing in your reply, and end your turn.)";
}

export function checkpointCarryOnPrompt(why: CarryOnReason): string {
  return `(Cantrip checkpoint: ${CHECKPOINT_CARRY_ON_PHRASES[why]}, so the context was not replaced and everything you know is still `
    + "here. Carry on with the task from your next step. Don't write another checkpoint unless Cantrip asks.)";
}

function clipMiddle(text: string, limit: number): string {
  if (text.length <= limit || limit <= 200) return text;
  const head = Math.floor((limit * 3) / 4);
  const tail = limit - head;
  return `${text.slice(0, head)}\n[… ${text.length - limit} characters left out by Cantrip …]\n${text.slice(text.length - tail)}`;
}

/** What the host knows about the tab by itself, so nothing depends on the agent's memory. */
export interface CheckpointFacts {
  workdir: string;
  branch?: string;
  queuedMessages: number;
}

/** The first message of the new session: what the host knows, the checkpoint, the request. */
export function checkpointContinuationPrompt(original: string, checkpointText: string, facts: CheckpointFacts, segment: number): string {
  const known: string[] = [];
  if (facts.workdir) known.push(`- Folder: ${facts.workdir}${facts.branch ? ` (git branch ${facts.branch})` : ""}`);
  known.push("- Open waits: none registered with Cantrip");
  known.push("- Leases this tab holds: none");
  if (facts.queuedMessages > 0) {
    known.push(`- Messages queued behind this turn: ${facts.queuedMessages} (Cantrip delivers them; don't wait for them)`);
  }
  return [
    "(Cantrip continued this task in a fresh context to keep a long turn affordable. This is "
      + `part ${segment + 1} of the same turn, not a new request. Nothing of the earlier context is `
      + "here except what follows: you wrote the checkpoint below just before the switch. Trust it, "
      + "check the state it describes before you build on it (git status, the files and waits it "
      + "names), then carry on from its next steps. Open a file it points to when a step needs it. "
      + "Don't redo finished work, don't start over, "
      + "don't ask the user to repeat anything and don't summarise the checkpoint back.)",
    `What Cantrip knows about this tab right now:\n${known.join("\n")}`,
    `Your checkpoint:\n\`\`\`${CHECKPOINT_FENCE}\n${checkpointText}\n\`\`\``,
    `The original request, as it was sent:\n${clipMiddle(original, CHECKPOINT_ORIGINAL_LIMIT)}`,
  ].join("\n\n");
}

type Phase = "watching" | "requested" | "repairing" | "switching" | "off";

/**
 * One turn's checkpoint state. `handle(event, at)` returns the decisions for that event; `at`
 * is seconds on any clock that only moves forward.
 */
export class CheckpointEngine {
  readonly policy: CheckpointPolicy;
  private index = 0;
  private finished: CheckpointSegmentRecord[] = [];
  private phase: Phase = "watching";
  private reason: CheckpointReason | null = null;
  /** A `request` decision the host has not answered yet. */
  private pending: CheckpointReason | null = null;
  /** What the agent wrote since the request and its last tool call. */
  private tail = "";
  /** The complete checkpoint the last `switch` decision was made for. */
  private block = "";
  private started: number;
  private tools = new Set<string>();
  private modelCalls = 0;
  private inputTokens = 0;
  private contextTokens: number | null = null;
  private firstContextTokens: number | null = null;
  private peakContextTokens: number | null = null;
  private estimated = false;
  private requests = 0;
  private nextRequestAtTools = 0;
  private moveAsked = false;

  constructor(public capabilities: BackendTurnCapabilities, policy: Partial<CheckpointPolicy> = {}, at = 0) {
    this.policy = { ...DEFAULT_CHECKPOINT_POLICY, ...policy };
    this.started = at;
  }

  get checkpoints(): number {
    return this.finished.length;
  }

  get segmentIndex(): number {
    return this.index;
  }

  get toolCalls(): number {
    return this.tools.size;
  }

  get latestContextTokens(): number | null {
    return this.contextTokens;
  }

  /** Reply text matters only while a checkpoint is expected. */
  get wantsText(): boolean {
    return this.phase === "requested" || this.phase === "repairing";
  }

  /** The text of the checkpoint the last `switch` decision was made for. */
  get checkpointText(): string {
    return this.block;
  }

  private due(at: number): CheckpointReason | null {
    const p = this.policy;
    if (p.moving) return this.tools.size ? "move" : null;
    if (!p.enabled || this.tools.size < p.minToolCalls || this.contextTokens === null) return null;
    if (this.contextTokens >= p.contextTokens) return "context";
    if (this.contextTokens < p.floorTokens) return null;
    if (this.tools.size >= p.toolCalls) return "toolCalls";
    if (this.inputTokens >= p.inputTokens) return "inputTokens";
    if (Math.max(0, at - this.started) >= p.wallSeconds) return "wallTime";
    return null;
  }

  private lapse(): void {
    this.phase = "watching";
    this.reason = null;
    this.nextRequestAtTools = this.tools.size + this.policy.retrySpacing;
  }

  private record(endedBy: CheckpointReason | null, at: number): CheckpointSegmentRecord {
    return {
      index: this.index,
      toolCalls: this.tools.size,
      modelCalls: this.modelCalls,
      inputTokens: this.inputTokens,
      firstContextTokens: this.firstContextTokens,
      peakContextTokens: this.peakContextTokens,
      wallMS: Math.max(0, Math.round((at - this.started) * 1000)),
      endedBy,
      ...(this.estimated ? { estimated: true as const } : {}),
    };
  }

  /** Every segment, the running one last; null for a turn that was never checkpointed. */
  records(at: number): CheckpointSegmentRecord[] | null {
    return this.finished.length ? [...this.finished, this.record(null, at)] : null;
  }

  handle(event: TurnEvent, at: number): CheckpointDecision[] {
    switch (event.type) {
      case "toolStarted":
        if (this.tools.has(event.id)) return [];
        this.tools.add(event.id);
        if (this.phase === "requested") {
          // A step started after the request: a checkpoint written before it is stale.
          this.tail = "";
          if (this.tools.size >= this.nextRequestAtTools) {
            this.lapse();
            return [{ type: "lapse" }];
          }
        }
        return [];
      case "toolEnded":
        return [];
      case "modelCall":
        this.modelCalls += 1;
        this.inputTokens += event.inputTokens ?? 0;
        if (event.estimated) this.estimated = true;
        if (!event.subagent && event.inputTokens !== null) {
          this.contextTokens = event.inputTokens;
          this.firstContextTokens = this.firstContextTokens ?? event.inputTokens;
          this.peakContextTokens = Math.max(this.peakContextTokens ?? 0, event.inputTokens);
        }
        return [];
      case "text":
        if (this.wantsText) this.tail += event.text;
        return [];
      case "safePoint": {
        if (this.phase !== "watching" || this.pending !== null) return [];
        // The first request for a move waits for no spacing an earlier request left behind.
        if (this.policy.moving ? this.moveAsked && this.tools.size < this.nextRequestAtTools
          : this.requests >= this.policy.maxRequestsPerSegment || this.tools.size < this.nextRequestAtTools) return [];
        const reason = this.due(at);
        if (reason === null || !supportsCheckpoints(this.capabilities) || event.deliverable === false) return [];
        // Put off, not dropped: asked again some tool calls later.
        this.nextRequestAtTools = this.tools.size + this.policy.retrySpacing;
        this.moveAsked = reason === "move";
        if (event.backgroundWork) return [{ type: "defer", reason, why: "backgroundWork" }];
        if (event.pendingInput) return [{ type: "defer", reason, why: "pendingInput" }];
        this.pending = reason;
        return [{ type: "request", reason, channel: this.capabilities.noteDelivery as "midTurn" | "toolResult" }];
      }
      case "hold":
        if (this.pending !== null) {
          const reason = this.pending;
          this.pending = null;
          return [{ type: "defer", reason, why: event.why }];
        }
        if (this.phase === "switching") {
          this.lapse();
          return [{ type: "carryOn", why: event.why === "backgroundWork" ? "backgroundWork" : "lease" }];
        }
        return [];
      case "noteDelivery":
        if (event.state === "sent") {
          if (this.pending === null) return [];
          this.reason = this.pending;
          this.pending = null;
          this.phase = "requested";
          this.requests += 1;
          this.nextRequestAtTools = this.tools.size + this.policy.retrySpacing;
          this.tail = "";
          return [];
        }
        if (this.pending !== null) {
          this.pending = null;
          this.nextRequestAtTools = this.tools.size + this.policy.retrySpacing;
          return [{ type: "lapse" }];
        }
        if (this.phase === "requested") {
          this.lapse();
          return [{ type: "lapse" }];
        }
        return [];
      case "turnEnded": {
        this.pending = null;
        if (this.phase !== "requested" && this.phase !== "repairing") return [{ type: "finish" }];
        const repaired = this.phase === "repairing";
        const parsed = parseCheckpoint(this.tail);
        if (parsed.kind === "valid") {
          if (event.backgroundWork) {
            this.lapse();
            return [{ type: "carryOn", why: "backgroundWork" }];
          }
          this.phase = "switching";
          this.block = parsed.text;
          return [{ type: "switch", reason: this.reason!, segment: this.index + 1 }];
        }
        if (repaired) {
          // Never drop a context without a usable checkpoint: the run keeps its session.
          this.phase = "off";
          return [{ type: "carryOn", why: "incomplete" }];
        }
        if (parsed.kind === "incomplete") {
          this.phase = "repairing";
          this.tail = "";
          return [{ type: "repair", missing: parsed.missing }];
        }
        this.phase = "watching";
        this.reason = null;
        return [{ type: "finish" }];
      }
      case "sessionReset": {
        if (this.phase !== "switching") return [];
        const reason = this.reason!;
        this.finished.push(this.record(reason, at));
        this.index += 1;
        this.started = at;
        this.tools = new Set();
        this.modelCalls = 0;
        this.inputTokens = 0;
        this.contextTokens = null;
        this.firstContextTokens = null;
        this.peakContextTokens = null;
        this.estimated = false;
        this.requests = 0;
        this.nextRequestAtTools = 0;
        this.moveAsked = false;
        this.tail = "";
        this.phase = "watching";
        this.reason = null;
        return [{ type: "checkpointWritten", reason, segment: this.index }];
      }
    }
  }
}
