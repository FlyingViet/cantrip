import {
  appendFileSync,
  existsSync,
  mkdirSync,
  openSync,
  readFileSync,
  renameSync,
  rmSync,
  statSync,
  truncateSync,
  writeFileSync,
  closeSync,
  fsyncSync,
} from "node:fs";
import { dirname, join } from "node:path";
import type { CheckpointSegmentRecord } from "./checkpointEngine";

export type JournalEventKind =
  | "turn_started"
  | "message_started"
  | "output"
  | "tool_activity"
  | "attempt"
  | "backend_switched"
  | "interruption"
  | "approval"
  | "cancelled"
  | "result"
  | "context_checkpoint"
  | "conversation_reset"
  | "queue_added"
  | "queue_removed"
  | "queue_cleared"
  | "queue_reordered";

export interface JournalQueueItem {
  id: string;
  text: string;
  replyTo?: { messageID: string; excerpt: string; author?: string; quote?: string; sourceSessionID?: string };
}

export interface JournalActivity {
  id: string;
  title: string;
  toolName: string;
  state: "running" | "succeeded" | "failed" | "cancelled";
  input?: string;
  output?: string;
}

export interface JournalEvent {
  schemaVersion: 1;
  sequence: number;
  timestamp: string;
  sessionID: string;
  runID: string;
  kind: JournalEventKind;
  prompt?: string;
  backend?: string;
  workdir?: string;
  messageID?: string;
  role?: "user" | "assistant" | "error" | "handoff" | "freshStart";
  text?: string;
  thinking?: string;
  activity?: JournalActivity;
  queueItem?: JournalQueueItem;
  queueItemID?: string;
  queueOrder?: string[];
  attemptNumber?: number;
  reason?: string;
  tool?: string;
  decision?: string;
  decidedBy?: string;
  status?: string;
  /** `context_checkpoint`: the segment that just began. `result`: a checkpointed turn's counts. */
  segment?: number;
  checkpoints?: number;
  segments?: CheckpointSegmentRecord[];
}

export interface RecoveredMessage {
  id: string;
  role: "user" | "assistant" | "error" | "handoff" | "freshStart";
  text: string;
  thinking: string;
  activities: JournalActivity[];
}

export interface RecoveredRun {
  id: string;
  prompt: string;
  backend?: string;
  workdir?: string;
  startedAt: string;
  attemptNumber: number;
  stoppedOnFailure: boolean;
  lastInterruptionReason?: string;
  messages: RecoveredMessage[];
}

export interface RecoveryState {
  activeRun: RecoveredRun | null;
  queued: JournalQueueItem[];
  lastRunID?: string;
}

const SECRET_PATTERNS: Array<{ rx: RegExp; replacement: string }> = [
  { rx: /(Bearer\s+)[A-Za-z0-9._\-~+/=]{8,}/gi, replacement: "$1[REDACTED]" },
  { rx: /\b(gh[pousr]_[A-Za-z0-9]{16,}|sk-[A-Za-z0-9\-_]{16,}|xox[baprs]-[A-Za-z0-9\-]{10,})\b/g, replacement: "[REDACTED]" },
  { rx: /((?:token|secret|password|passwd|api[_-]?key|authorization)\s*[:=]\s*['"]?)([^\s'";,&]{6,})/gi, replacement: "$1[REDACTED]" },
  { rx: /-----BEGIN [A-Z0-9 ]+PRIVATE KEY-----[\s\S]*?-----END [A-Z0-9 ]+PRIVATE KEY-----/g, replacement: "[REDACTED]" },
];

export function redactSecrets(raw: string): string {
  let out = raw;
  for (const { rx, replacement } of SECRET_PATTERNS) {
    out = out.replace(rx, replacement);
  }
  return out;
}

const TERMINAL_KINDS = new Set<JournalEventKind>(["result", "cancelled", "conversation_reset"]);
const COMPACT_THRESHOLD_BYTES = 2 * 1024 * 1024;

export class HostRunJournal {
  readonly filePath: string;
  private nextSequence = 1;

  constructor(readonly sessionID: string, directory: string) {
    mkdirSync(directory, { recursive: true, mode: 0o700 });
    this.filePath = join(directory, `${sessionID}.jsonl`);
    this.initialize();
  }

  private initialize(): void {
    if (!existsSync(this.filePath)) {
      writeFileSync(this.filePath, "", { mode: 0o600 });
      return;
    }
    const { events, completeBytes, size, maxSequence } = HostRunJournal.loadFile(this.filePath);
    this.nextSequence = maxSequence + 1;
    // Truncate an incomplete crashed tail so subsequent lines parse cleanly.
    if (size > completeBytes) {
      truncateSync(this.filePath, completeBytes);
    }
    if (size > COMPACT_THRESHOLD_BYTES) {
      this.compact(events);
    }
  }

  append(event: Omit<JournalEvent, "schemaVersion" | "sequence" | "timestamp" | "sessionID">, durable = false): JournalEvent {
    const stamped: JournalEvent = {
      ...event,
      schemaVersion: 1,
      sequence: this.nextSequence++,
      timestamp: new Date().toISOString(),
      sessionID: this.sessionID,
    };
    const serialized = `${redactSecrets(JSON.stringify(stamped))}\n`;
    mkdirSync(dirname(this.filePath), { recursive: true, mode: 0o700 });
    appendFileSync(this.filePath, serialized, { encoding: "utf8", mode: 0o600 });
    if (durable) {
      const fd = openSync(this.filePath, "r+");
      try {
        fsyncSync(fd);
      } finally {
        closeSync(fd);
      }
    }
    if (TERMINAL_KINDS.has(event.kind)) {
      try {
        if (statSync(this.filePath).size > COMPACT_THRESHOLD_BYTES) {
          this.compact(HostRunJournal.loadFile(this.filePath).events);
        }
      } catch {
        // Compaction is best-effort.
      }
    }
    return stamped;
  }

  recoveryState(): RecoveryState | null {
    return HostRunJournal.replay(HostRunJournal.loadFile(this.filePath).events);
  }

  remove(): void {
    rmSync(this.filePath, { force: true });
  }

  compact(events?: JournalEvent[]): void {
    const all = events ?? HostRunJournal.loadFile(this.filePath).events;
    const state = HostRunJournal.replay(all);
    if (!all.length) return;
    let kept: JournalEvent[];
    if (state?.activeRun) {
      const startIndex = findLastIndex(all, (e) => e.kind === "turn_started" && e.runID === state.activeRun!.id);
      const queueOnly = startIndex > 0 ? all.slice(0, startIndex).filter((e) => e.kind.startsWith("queue_")) : [];
      kept = startIndex >= 0 ? [...queueOnly, ...all.slice(startIndex)] : all;
    } else {
      const queueOnly = all.filter((e) => e.kind.startsWith("queue_"));
      const last = all[all.length - 1];
      kept = queueOnly.includes(last) ? queueOnly : [...queueOnly, last];
    }
    if (kept.length >= all.length) return;
    const tmp = `${this.filePath}.compact`;
    writeFileSync(tmp, kept.map((e) => `${JSON.stringify(e)}\n`).join(""), { mode: 0o600 });
    renameSync(tmp, this.filePath);
  }

  static loadFile(filePath: string): { events: JournalEvent[]; completeBytes: number; size: number; maxSequence: number } {
    if (!existsSync(filePath)) return { events: [], completeBytes: 0, size: 0, maxSequence: 0 };
    const buf = readFileSync(filePath);
    const size = buf.length;
    const events: JournalEvent[] = [];
    let completeBytes = 0;
    let maxSequence = 0;
    let offset = 0;
    while (offset < size) {
      const nl = buf.indexOf(0x0a, offset);
      if (nl === -1) break;
      const slice = buf.subarray(offset, nl).toString("utf8").trim();
      completeBytes = nl + 1;
      offset = nl + 1;
      if (!slice) continue;
      try {
        const parsed = JSON.parse(slice) as JournalEvent;
        if (parsed && typeof parsed.kind === "string" && typeof parsed.runID === "string") {
          events.push(parsed);
          if (typeof parsed.sequence === "number" && parsed.sequence > maxSequence) {
            maxSequence = parsed.sequence;
          }
        }
      } catch {
        // Ignore corrupted line.
      }
    }
    return { events, completeBytes, size, maxSequence };
  }

  static replay(events: JournalEvent[]): RecoveryState | null {
    if (!events.length) return null;
    const queueOrder: string[] = [];
    const queueMap = new Map<string, JournalQueueItem>();
    for (const event of events) {
      switch (event.kind) {
        case "queue_added":
          if (event.queueItem?.id) {
            if (!queueMap.has(event.queueItem.id)) queueOrder.push(event.queueItem.id);
            queueMap.set(event.queueItem.id, event.queueItem);
          }
          break;
        case "queue_removed": {
          const id = event.queueItem?.id ?? event.queueItemID;
          if (id) {
            queueMap.delete(id);
            const idx = queueOrder.indexOf(id);
            if (idx >= 0) queueOrder.splice(idx, 1);
          }
          break;
        }
        case "queue_cleared":
          queueMap.clear();
          queueOrder.length = 0;
          break;
        case "queue_reordered":
          if (Array.isArray(event.queueOrder)) {
            const seen = new Set<string>();
            const nextOrder: string[] = [];
            for (const id of event.queueOrder) {
              if (queueMap.has(id) && !seen.has(id)) {
                seen.add(id);
                nextOrder.push(id);
              }
            }
            for (const id of queueOrder) {
              if (queueMap.has(id) && !seen.has(id)) {
                seen.add(id);
                nextOrder.push(id);
              }
            }
            queueOrder.length = 0;
            queueOrder.push(...nextOrder);
          }
          break;
        case "turn_started":
        case "message_started":
          if (event.queueItemID) {
            queueMap.delete(event.queueItemID);
            const idx = queueOrder.indexOf(event.queueItemID);
            if (idx >= 0) queueOrder.splice(idx, 1);
          }
          break;
        default:
          break;
      }
    }
    const queued = queueOrder.map((id) => queueMap.get(id)!).filter(Boolean);
    const startIdx = findLastIndex(events, (e) => e.kind === "turn_started");
    if (startIdx < 0) {
      return queued.length ? { activeRun: null, queued, lastRunID: events[events.length - 1]?.runID } : null;
    }
    const start = events[startIdx];
    const tail = events.slice(startIdx).filter((e) => e.runID === start.runID);
    if (tail.some((e) => TERMINAL_KINDS.has(e.kind))) {
      return queued.length ? { activeRun: null, queued, lastRunID: start.runID } : null;
    }

    const activeRun: RecoveredRun = {
      id: start.runID,
      prompt: start.prompt ?? "",
      backend: start.backend,
      workdir: start.workdir,
      startedAt: start.timestamp,
      attemptNumber: 1,
      stoppedOnFailure: false,
      messages: [],
    };
    const msgIdx = new Map<string, number>();

    for (const event of tail.slice(1)) {
      switch (event.kind) {
        case "message_started":
          if (!event.messageID || !event.role) break;
          if (msgIdx.has(event.messageID)) {
            activeRun.messages[msgIdx.get(event.messageID)!].text = event.text ?? "";
          } else {
            msgIdx.set(event.messageID, activeRun.messages.length);
            activeRun.messages.push({
              id: event.messageID,
              role: event.role,
              text: event.text ?? "",
              thinking: event.thinking ?? "",
              activities: [],
            });
          }
          break;
        case "output":
          if (!event.messageID) break;
          if (!msgIdx.has(event.messageID)) {
            msgIdx.set(event.messageID, activeRun.messages.length);
            activeRun.messages.push({ id: event.messageID, role: event.role ?? "assistant", text: "", thinking: "", activities: [] });
          }
          const msg = activeRun.messages[msgIdx.get(event.messageID)!];
          if (event.text) msg.text += event.text;
          if (event.thinking) msg.thinking += event.thinking;
          break;
        case "tool_activity":
          if (!event.messageID || !event.activity) break;
          if (!msgIdx.has(event.messageID)) {
            msgIdx.set(event.messageID, activeRun.messages.length);
            activeRun.messages.push({ id: event.messageID, role: "assistant", text: "", thinking: "", activities: [] });
          }
          const target = activeRun.messages[msgIdx.get(event.messageID)!];
          const existing = target.activities.findIndex((a) => a.id === event.activity!.id);
          if (existing >= 0) target.activities[existing] = event.activity;
          else target.activities.push(event.activity);
          break;
        case "attempt":
          if (event.attemptNumber && event.attemptNumber > activeRun.attemptNumber) {
            activeRun.attemptNumber = event.attemptNumber;
          }
          if (event.backend) activeRun.backend = event.backend;
          activeRun.stoppedOnFailure = false;
          break;
        case "backend_switched":
          if (event.backend) activeRun.backend = event.backend;
          break;
        case "interruption":
          activeRun.lastInterruptionReason = event.reason;
          if (
            event.reason !== "Cantrip exited before the run reached a terminal state." &&
            event.reason !== "Cantrip restarted gracefully before the run reached a terminal state."
          ) {
            activeRun.stoppedOnFailure = true;
          }
          break;
        default:
          break;
      }
    }
    return { activeRun, queued, lastRunID: start.runID };
  }
}

function findLastIndex<T>(items: T[], predicate: (item: T) => boolean): number {
  for (let i = items.length - 1; i >= 0; i--) {
    if (predicate(items[i])) return i;
  }
  return -1;
}

export function runJournalDir(hostDataDir: string): string {
  return join(hostDataDir, "runs");
}
