// Pure, DOM-free Option 1 Activity Strip & Inspector Timeline model for Windows Gateway.
import type {
  RemoteHandoffResult,
  RemoteMessage,
  RemoteReasoningStep,
  RemoteSessionSummary,
  RemoteTurnActivityEvent,
} from "../api/types";
import { subagentLive } from "./format";
import { workFold } from "../ui/transcript/workNotes";

export type ActivityFilter = "timeline" | "builds" | "agents" | "steps";
export type SummaryTone = "muted" | "active" | "warning" | "danger";

export interface TurnActivityModel {
  messageID: string;
  sessionID: string;
  title: string;
  createdAt?: number;
  completedAt?: number;
  isLive: boolean;
  isRunning: boolean;
  needsInput: boolean;
  hasUnresolvedFailure: boolean;
  timeline: RemoteTurnActivityEvent[];
  builds: RemoteTurnActivityEvent[];
  consultations: RemoteTurnActivityEvent[];
  steps: RemoteTurnActivityEvent[];
  latestBuild: RemoteTurnActivityEvent | null;
  resolvedFailed: RemoteTurnActivityEvent[];
  notesText: string;
  noteCount: number;
  reasoningBytes: number;
  hasActivity: boolean;
  totalItems: number;
  progressFraction: number | null;
  rawCardsByID: Map<string, RemoteHandoffResult>;
}

export function formatActivityClock(unixSeconds?: number): string {
  if (!unixSeconds || !Number.isFinite(unixSeconds) || unixSeconds <= 0) return "";
  return new Date(unixSeconds * 1000).toLocaleTimeString([], { hour: "numeric", minute: "2-digit" });
}

export function formatActivityDuration(seconds?: number): string {
  if (seconds == null || !Number.isFinite(seconds) || seconds < 0) return "";
  const total = Math.floor(seconds);
  if (total < 60) return `0:${String(total).padStart(2, "0")}`;
  const mins = Math.floor(total / 60);
  const secs = total % 60;
  if (mins < 60) return `${mins}m ${String(secs).padStart(2, "0")}s`;
  return `${Math.floor(mins / 60)}h ${mins % 60}m`;
}

export function formatLiveDuration(startedAt?: number, finishedAt?: number, nowSec?: number): string {
  if (!startedAt || !Number.isFinite(startedAt) || startedAt <= 0) return "";
  const stop = finishedAt && Number.isFinite(finishedAt) ? finishedAt : (nowSec ?? Date.now() / 1000);
  return formatActivityDuration(Math.max(0, stop - startedAt));
}

export function isTimelineEventActive(ev: RemoteTurnActivityEvent): boolean {
  return ev.state === "running" || ev.state === "working" || ev.state === "needsInput" || ev.state === "queued" || ev.state === "idle";
}

export function isAssistantTurn(m: RemoteMessage): boolean {
  return m.role === "assistant" && !m.childResult;
}

export function foldTurnConsultations(messages: RemoteMessage[]): {
  byOwner: Map<string, RemoteHandoffResult[]>;
  foldedIDs: Set<string>;
} {
  const byOwner = new Map<string, RemoteHandoffResult[]>();
  const foldedIDs = new Set<string>();
  const assistantIDs = new Set(messages.filter(isAssistantTurn).map((m) => m.id));

  for (let i = 0; i < messages.length; i++) {
    const msg = messages[i];
    if (!(msg.role === "handoff" && msg.handoffResult && msg.handoffResult.kind === "ask")) continue;
    let owner: string | null = null;
    if (msg.activityOwnerMessageID && assistantIDs.has(msg.activityOwnerMessageID)) {
      owner = msg.activityOwnerMessageID;
    } else if (msg.threadID) {
      const match = [...messages].reverse().find((m) => isAssistantTurn(m) && m.threadID === msg.threadID);
      if (match) owner = match.id;
    }
    if (!owner) {
      const prev = messages.slice(0, i).reverse().find(isAssistantTurn);
      const next = messages.slice(i + 1).find(isAssistantTurn);
      owner = prev?.id ?? next?.id ?? null;
    }
    if (owner) {
      const list = byOwner.get(owner) ?? [];
      list.push(msg.handoffResult);
      byOwner.set(owner, list);
      foldedIDs.add(msg.id);
    }
  }
  return { byOwner, foldedIDs };
}

export function buildTurnActivityModel(
  message: RemoteMessage,
  foldedConsults: RemoteHandoffResult[],
  session: RemoteSessionSummary,
  isLive: boolean,
): TurnActivityModel {
  const events: RemoteTurnActivityEvent[] = Array.isArray(message.activityTimeline)
    ? message.activityTimeline.map((e) => ({ ...e }))
    : [];
  const seen = new Set(events.map((e) => e.id));
  const rawCardsByID = new Map<string, RemoteHandoffResult>();
  let seq = events.reduce((m, e) => Math.max(m, e.sequence || 0), 0) + 1;

  const builds = message.builds ?? [];
  for (const b of builds) {
    const id = `build:${b.id}`;
    if (seen.has(id)) continue;
    seen.add(id);
    events.push({
      id,
      kind: "build",
      title: b.title || "Build",
      detail: b.project,
      state: b.state || "succeeded",
      startedAt: b.startedAt,
      finishedAt: b.finishedAt,
      timelineAt: b.finishedAt ?? b.startedAt ?? message.createdAt ?? 0,
      sequence: seq++,
      durationSeconds: b.duration,
      exitCode: b.exitCode,
      project: b.project,
      isTransfer: b.isTransfer,
      logText: b.logText,
      activityID: b.id,
    });
  }

  if (!builds.length && Array.isArray(message.cards)) {
    for (const c of message.cards) {
      if (c.type !== "build" && c.type !== "transfer") continue;
      const id = `build:${c.id}`;
      if (seen.has(id)) continue;
      seen.add(id);
      const hdr = (c.blocks ?? []).find((b) => b.type === "header");
      const prog = (c.blocks ?? []).find((b) => b.type === "progress") as
        | { startedAt?: string; finishedAt?: string; tone?: string; detail?: string }
        | undefined;
      const sSec = prog?.startedAt ? Date.parse(prog.startedAt) / 1000 : undefined;
      const eSec = prog?.finishedAt ? Date.parse(prog.finishedAt) / 1000 : undefined;
      const st = prog?.tone === "negative" ? "failed" : prog?.tone === "warning" ? "stopped" : eSec ? "succeeded" : "running";
      events.push({
        id,
        kind: "build",
        title: (hdr as { title?: string } | undefined)?.title || c.source?.name || "Build",
        detail: prog?.detail,
        state: st,
        startedAt: Number.isFinite(sSec) ? sSec : undefined,
        finishedAt: Number.isFinite(eSec) ? eSec : undefined,
        timelineAt: (Number.isFinite(eSec) ? eSec : Number.isFinite(sSec) ? sSec : message.createdAt) ?? 0,
        sequence: seq++,
        durationSeconds: sSec && eSec ? Math.max(0, eSec - sSec) : undefined,
        isTransfer: c.type === "transfer",
      });
    }
  }

  const rSteps = (message.reasoning ?? []).filter((s) => s.title || s.text);
  const effectiveReasoning: RemoteReasoningStep[] = rSteps.length
    ? rSteps
    : message.thinking?.trim()
      ? [{ title: "Reasoning", text: message.thinking.trim(), number: 1 }]
      : [];
  effectiveReasoning.forEach((step, idx) => {
    const num = step.number ?? idx + 1;
    const id = `reasoning:${num}`;
    const existing = events.find((e) => e.id === id);
    if (existing) {
      if (!existing.detail && step.text) existing.detail = step.text;
      return;
    }
    seen.add(id);
    events.push({
      id,
      kind: "reasoning",
      title: step.title || `Reasoning ${num}`,
      detail: step.text || undefined,
      state: isLive && idx === effectiveReasoning.length - 1 ? "running" : "completed",
      startedAt: step.timestamp,
      finishedAt: step.timestamp,
      timelineAt: step.timestamp ?? message.createdAt ?? 0,
      sequence: seq++,
      stepNumber: num,
    });
  });

  const buildActIDs = new Set(builds.map((b) => b.id));
  for (const act of message.activities ?? []) {
    if (buildActIDs.has(act.id)) continue;
    const id = `step:${act.id}`;
    if (seen.has(id)) continue;
    seen.add(id);
    events.push({
      id,
      kind: "step",
      title: act.title || act.toolName || "Step",
      detail: act.input,
      state: act.state || "succeeded",
      startedAt: act.startedAt,
      finishedAt: act.finishedAt,
      timelineAt: act.finishedAt ?? act.startedAt ?? message.createdAt ?? 0,
      sequence: seq++,
      durationSeconds: act.startedAt && act.finishedAt ? Math.max(0, act.finishedAt - act.startedAt) : undefined,
      toolName: act.toolName,
      logText: act.output,
      activityID: act.id,
    });
  }

  for (const sub of message.subagents ?? []) {
    const id = `subagent:${sub.id}`;
    if (seen.has(id)) continue;
    seen.add(id);
    events.push({
      id,
      kind: "subagent",
      title: sub.name || sub.agentType || "Subagent",
      detail: sub.summary || sub.latestMessage,
      state: subagentLive(sub) ? "running" : sub.status === "failed" ? "failed" : "completed",
      startedAt: sub.startedAt,
      finishedAt: sub.finishedAt,
      timelineAt: sub.finishedAt ?? sub.startedAt ?? message.createdAt ?? 0,
      sequence: seq++,
      durationSeconds: sub.startedAt && sub.finishedAt ? Math.max(0, sub.finishedAt - sub.startedAt) : undefined,
      activityID: sub.id,
    });
  }

  for (const card of foldedConsults) {
    const id = `consult:${card.delegationID}`;
    rawCardsByID.set(id, card);
    const name = card.tabTitle || "Specialist Agent";
    const done = card.state !== "working" && card.state !== "needsInput";
    const end = done ? (card.finishedAt ?? card.updatedAt) : undefined;
    const out = (card.fullOutput ?? card.detail ?? "").trim();
    const existing = events.find((e) => e.id === id);
    if (existing) {
      if (!existing.fullOutput && out) existing.fullOutput = out;
      continue;
    }
    seen.add(id);
    events.push({
      id,
      kind: "consultation",
      title: card.kind === "ask" ? `Consulted @${name}` : name,
      detail: (card.summary || "").trim() || undefined,
      state: card.state || "completed",
      startedAt: card.startedAt,
      finishedAt: end,
      timelineAt: end ?? card.startedAt ?? message.createdAt ?? 0,
      sequence: seq++,
      durationSeconds: card.startedAt && end ? Math.max(0, end - card.startedAt) : undefined,
      agentName: name,
      agentAccent: card.agentAccent,
      delegationID: card.delegationID,
      tabID: card.tabID,
      isAsk: card.kind === "ask",
      fullOutput: out || undefined,
    });
  }

  events.sort((a, b) => (a.timelineAt - b.timelineAt) || (a.sequence - b.sequence));

  const text = (message.images?.length ? message.displayText : undefined) ?? message.displayText ?? message.text ?? "";
  const fold = session.isLocalPrivate || message.isLocalPrivate ? null : workFold(text, message.work, isLive);
  const buildEvs = events.filter((e) => e.kind === "build");
  const consultEvs = events.filter((e) => e.kind === "consultation");
  const stepEvs = events.filter((e) => e.kind === "step" || e.kind === "subagent" || e.kind === "reasoning" || e.kind === "note");
  const latestBuild = [...buildEvs].reverse().find(isTimelineEventActive) ?? buildEvs[buildEvs.length - 1] ?? null;
  const resolvedFailed = latestBuild && latestBuild.state === "succeeded"
    ? buildEvs.filter((e) => e.id !== latestBuild.id && e.state === "failed")
    : [];
  const isRunning = isLive || events.some(isTimelineEventActive);
  const needsInput = consultEvs.some((e) => e.state === "needsInput");
  const hasUnresolvedFailure = latestBuild?.state === "failed" || consultEvs.some((e) => e.state === "failed");

  let progressFraction: number | null = null;
  if (isRunning) {
    const runningBuild = [...builds].reverse().find((b) => b.state === "running");
    if (runningBuild?.step && runningBuild.step.total > 0) {
      progressFraction = Math.max(0.08, Math.min(1, runningBuild.step.current / runningBuild.step.total));
    } else if (consultEvs.length > 0) {
      const done = consultEvs.filter((c) => !isTimelineEventActive(c)).length;
      if (done > 0 && done < consultEvs.length) progressFraction = done / consultEvs.length;
    }
  }

  return {
    messageID: message.id,
    sessionID: session.id,
    title: message.author || (session.isCantripHome ? "Cantrip Home" : "Cantrip"),
    createdAt: message.createdAt,
    completedAt: message.completedAt,
    isLive,
    isRunning,
    needsInput,
    hasUnresolvedFailure,
    timeline: events,
    builds: buildEvs,
    consultations: consultEvs,
    steps: stepEvs,
    latestBuild,
    resolvedFailed,
    notesText: fold?.notes ?? "",
    noteCount: fold?.work.notes ?? 0,
    reasoningBytes: message.reasoningBytes ?? 0,
    hasActivity: events.length > 0 || (message.reasoningBytes ?? 0) > 0 || Boolean(fold?.notes?.trim()),
    totalItems: Math.max(events.length - resolvedFailed.length, fold?.work.notes ?? 0),
    progressFraction,
    rawCardsByID,
  };
}

export function standaloneConsultationModel(
  message: RemoteMessage,
  result: RemoteHandoffResult,
  sessionID: string,
): TurnActivityModel {
  const name = result.tabTitle || "Specialist Agent";
  const done = result.state !== "working" && result.state !== "needsInput";
  const end = done ? (result.finishedAt ?? result.updatedAt) : undefined;
  const out = (result.fullOutput ?? result.detail ?? "").trim();
  const ev: RemoteTurnActivityEvent = {
    id: `consult:${result.delegationID}`,
    kind: "consultation",
    title: result.kind === "ask" ? `Consulted @${name}` : name,
    detail: (result.summary || "").trim() || undefined,
    state: result.state || "completed",
    startedAt: result.startedAt,
    finishedAt: end,
    timelineAt: end ?? result.startedAt ?? 0,
    sequence: 1,
    durationSeconds: result.startedAt && end ? Math.max(0, end - result.startedAt) : undefined,
    agentName: name,
    agentAccent: result.agentAccent,
    delegationID: result.delegationID,
    tabID: result.tabID,
    isAsk: result.kind === "ask",
    fullOutput: out || undefined,
  };
  return {
    messageID: message.id,
    sessionID,
    title: `@${name}`,
    createdAt: result.startedAt,
    completedAt: end,
    isLive: result.state === "working",
    isRunning: result.state === "working",
    needsInput: result.state === "needsInput",
    hasUnresolvedFailure: result.state === "failed",
    timeline: [ev],
    builds: [],
    consultations: [ev],
    steps: [],
    latestBuild: null,
    resolvedFailed: [],
    notesText: "",
    noteCount: 0,
    reasoningBytes: 0,
    hasActivity: true,
    totalItems: 1,
    progressFraction: null,
    rawCardsByID: new Map([[ev.id, result]]),
  };
}

export function activitySummaryParts(model: TurnActivityModel, nowSec?: number): { text: string; tone: SummaryTone }[] {
  const parts: { text: string; tone: SummaryTone }[] = [];
  if (model.latestBuild) {
    const dur = formatLiveDuration(model.latestBuild.startedAt, model.latestBuild.finishedAt, nowSec);
    parts.push({
      text: [model.latestBuild.title, dur].filter(Boolean).join(" "),
      tone: model.latestBuild.state === "failed" ? "danger" : isTimelineEventActive(model.latestBuild) ? "active" : "muted",
    });
  }
  if (model.consultations.length) {
    const done = model.consultations.filter((c) => !isTimelineEventActive(c)).length;
    const act = model.consultations.filter(isTimelineEventActive).length;
    if (done && act) {
      parts.push({ text: `${done} ${done === 1 ? "consult" : "consults"} done`, tone: "muted" });
      parts.push({ text: `${act} working`, tone: "warning" });
    } else if (act) {
      parts.push({ text: `${act} ${act === 1 ? "consult" : "consults"} working`, tone: "warning" });
    } else {
      parts.push({ text: `${done} ${done === 1 ? "consult" : "consults"}`, tone: "muted" });
    }
  }
  const toolSteps = model.timeline.filter((e) => e.kind === "step" || e.kind === "subagent").length;
  const rSteps = model.timeline.filter((e) => e.kind === "reasoning").length;
  if (toolSteps) {
    parts.push({ text: `${toolSteps} ${toolSteps === 1 ? "step" : "steps"}`, tone: "muted" });
  } else if (rSteps && !parts.length) {
    const lastR = [...model.timeline].reverse().find((e) => e.kind === "reasoning");
    parts.push({ text: model.isRunning && lastR?.title ? lastR.title : `${rSteps} ${rSteps === 1 ? "step" : "steps"}`, tone: "muted" });
  }
  if (!parts.length && model.noteCount) {
    parts.push({ text: `${model.noteCount} ${model.noteCount === 1 ? "note" : "notes"}`, tone: "muted" });
  }
  if (!model.isRunning) {
    const end = model.completedAt ?? Math.max(0, ...model.timeline.map((e) => e.finishedAt ?? e.timelineAt ?? 0));
    if (model.createdAt && end - model.createdAt >= 1) {
      parts.push({ text: formatActivityDuration(end - model.createdAt), tone: "muted" });
    }
    const clk = formatActivityClock(end || model.createdAt);
    if (clk) parts.push({ text: clk, tone: "muted" });
  }
  return parts;
}
