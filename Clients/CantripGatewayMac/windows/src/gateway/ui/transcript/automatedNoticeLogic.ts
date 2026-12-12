import type { RemoteAutomatedNotice } from "../../api/types";

export type AutomatedNoticeKind = "wait" | "scheduledStep" | "automated";
export type AutomatedNoticeTone = "neutral" | "success" | "warning";

export interface AutomatedNotice {
  kind: AutomatedNoticeKind;
  title: string;
  detail: string | null;
  exitCode: number | null;
  timedOut: boolean;
  stopped: boolean;
  duration: string | null;
  scheduledFor: string | null;
  logPath: string | null;
  earlierCount: number | null;
  late: boolean;
  tone: AutomatedNoticeTone;
  headline: string;
  summary: string;
  statusChip: string | null;
  durationChip: string | null;
  earlierChip: string | null;
  compactPreview: string;
  rawText: string;
}

const PREFIX = "(Automated:";
const DURATION_RE = /\bafter\s+(?:about\s+)?(\d+(?:\.\d+)?\s*(?:s|sec|secs|second|seconds|m|min|mins|minute|minutes|h|hr|hrs|hour|hours|d|day|days)(?:\s+\d+\s*(?:s|sec|m|min|h|hr))?)\b/i;

function extractBalancedHeader(trimmed: string): string | null {
  if (!trimmed.startsWith(PREFIX)) return null;
  const breakIdx = trimmed.indexOf("\n\n");
  const head = breakIdx >= 0 ? trimmed.slice(0, breakIdx) : trimmed;
  let depth = 0;
  let close = -1;
  for (let i = 0; i < head.length; i++) {
    const ch = head[i];
    if (ch === "(") depth += 1;
    else if (ch === ")") {
      depth -= 1;
      if (depth === 0) {
        close = i;
        break;
      }
    }
  }
  if (close < PREFIX.length) return null;
  return head.slice(PREFIX.length, close).trim();
}

function finalize(
  rawText: string,
  meta: {
    kind: AutomatedNoticeKind;
    title: string;
    detail?: string | null;
    exitCode?: number | null;
    timedOut?: boolean;
    stopped?: boolean;
    duration?: string | null;
    scheduledFor?: string | null;
    logPath?: string | null;
    earlierCount?: number | null;
    late?: boolean;
  },
): AutomatedNotice {
  const title = (meta.title ?? "").trim();
  const detail = meta.detail?.trim() || null;
  const exitCode = typeof meta.exitCode === "number" ? meta.exitCode : null;
  const timedOut = Boolean(meta.timedOut);
  const stopped = Boolean(meta.stopped);
  const duration = meta.duration?.trim() || null;
  const scheduledFor = meta.scheduledFor?.trim() || null;
  const logPath = meta.logPath?.trim() || null;
  const earlierCount = typeof meta.earlierCount === "number" && meta.earlierCount > 0 ? meta.earlierCount : null;
  const late = Boolean(meta.late);

  let tone: AutomatedNoticeTone = "neutral";
  if (meta.kind === "wait") {
    if (exitCode !== null) tone = exitCode === 0 ? "success" : "warning";
    else if (timedOut || stopped) tone = "warning";
  } else if (meta.kind === "scheduledStep" && late) {
    tone = "warning";
  }

  const headline = meta.kind === "wait"
    ? "Automated follow-up ran after wait"
    : meta.kind === "scheduledStep"
      ? "Automated scheduled step"
      : "Automated follow-up";

  const summary = meta.kind === "wait"
    ? (title ? `${headline}: ${title}` : headline)
    : meta.kind === "scheduledStep"
      ? (title ? `${headline}: ${title}` : "Automated scheduled step ran")
      : (title ? `${headline}: ${title}` : "Automated follow-up ran");

  let statusChip: string | null = null;
  if (meta.kind === "wait") {
    if (exitCode !== null) statusChip = exitCode === 0 ? "exit 0" : `Failed · exit ${exitCode}`;
    else if (timedOut) statusChip = "Timed out";
    else if (stopped) statusChip = "Stopped";
  } else if (meta.kind === "scheduledStep") {
    statusChip = late ? (scheduledFor ? `Late · ${scheduledFor}` : "Late") : scheduledFor;
  }

  const earlierChip = earlierCount ? `+${earlierCount} earlier` : null;
  const base = meta.kind === "wait"
    ? (title ? `Automated follow-up after wait: ${title}` : "Automated follow-up after wait")
    : meta.kind === "scheduledStep"
      ? (title ? `Scheduled step: ${title}` : "Scheduled step")
      : (title ? `Automated: ${title}` : "Automated follow-up");
  const metaParts = [statusChip, duration].filter(Boolean);
  const compactPreview = metaParts.length ? `${base} (${metaParts.join(", ")})` : base;

  return {
    kind: meta.kind,
    title,
    detail,
    exitCode,
    timedOut,
    stopped,
    duration,
    scheduledFor,
    logPath,
    earlierCount,
    late,
    tone,
    headline,
    summary,
    statusChip,
    durationChip: duration,
    earlierChip,
    compactPreview,
    rawText,
  };
}

export function parseAutomatedNotice(rawText: string, metadata?: RemoteAutomatedNotice | null): AutomatedNotice | null {
  const text = String(rawText ?? "");
  if (metadata && (metadata.kind === "wait" || metadata.kind === "scheduledStep" || metadata.kind === "automated")) {
    return finalize(text, metadata);
  }
  const normalized = text.replace(/\r\n/g, "\n");
  const trimmed = normalized.trim();
  const header = extractBalancedHeader(trimmed);
  if (!header) return null;
  const inner = header.endsWith(".") ? header.slice(0, -1).trim() : header;
  if (!inner) return null;

  const logMatch = normalized.match(/Its last output \(([^)\n]+)\):/);
  const logPath = logMatch ? logMatch[1].trim() : null;
  const earlierMatch = normalized.match(/This notice replaces (\d+) earlier one/);
  const earlierCount = earlierMatch ? Number(earlierMatch[1]) : null;

  if (inner.startsWith("your wait ")) {
    const body = inner.slice("your wait ".length).trim();
    let title = "";
    let how = "";
    if (body.startsWith("\u201c") && body.includes("\u201d ended:")) {
      const idx = body.indexOf("\u201d ended:");
      title = body.slice(1, idx).trim();
      how = body.slice(idx + "\u201d ended:".length).trim();
    } else if (body.startsWith('"') && body.includes('" ended:')) {
      const idx = body.indexOf('" ended:');
      title = body.slice(1, idx).trim();
      how = body.slice(idx + '" ended:'.length).trim();
    } else if (body.includes(" ended:")) {
      const idx = body.indexOf(" ended:");
      title = body.slice(0, idx).replace(/^["\u201c\u201d\s]+|["\u201c\u201d\s]+$/g, "").trim();
      how = body.slice(idx + " ended:".length).trim();
    } else {
      title = body.replace(/^["\u201c\u201d\s]+|["\u201c\u201d\s]+$/g, "").trim();
    }
    const exitMatch = how.match(/exited with status (-?\d+)/);
    const exitCode = exitMatch ? Number(exitMatch[1]) : null;
    const lower = how.toLowerCase();
    const timedOut = lower.includes("deadline") || lower.includes("timed out");
    const stopped = !timedOut && exitCode === null
      && (lower.includes("without an exit status") || lower.includes("stopped or killed"));
    const durMatch = how.match(DURATION_RE);
    return finalize(text, {
      kind: "wait",
      title,
      detail: how || null,
      exitCode,
      timedOut,
      stopped,
      duration: durMatch ? durMatch[1].trim() : null,
      logPath,
      earlierCount,
    });
  }

  const stepPrefix = "the step you scheduled for ";
  if (inner.startsWith(stepPrefix)) {
    const body = inner.slice(stepPrefix.length).trim();
    let scheduledFor: string | null = null;
    let title = body;
    const dueIdx = body.indexOf(" is due:");
    if (dueIdx >= 0) {
      scheduledFor = body.slice(0, dueIdx).trim() || null;
      title = body.slice(dueIdx + " is due:".length).trim();
    }
    const late = normalized.includes("(Delivered late:")
      || normalized.includes("(Home background runs were still running");
    return finalize(text, {
      kind: "scheduledStep",
      title,
      detail: scheduledFor ? `Scheduled for ${scheduledFor}` : null,
      scheduledFor,
      late,
      logPath,
      earlierCount,
    });
  }

  return finalize(text, {
    kind: "automated",
    title: inner,
    logPath,
    earlierCount,
  });
}

export function automatedNoticePreview(rawText: string): string | null {
  return parseAutomatedNotice(rawText)?.compactPreview ?? null;
}
