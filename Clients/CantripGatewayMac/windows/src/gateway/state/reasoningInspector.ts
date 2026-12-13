// Pure reasoning extraction & summary helpers for the Windows Inspector -> Reasoning tab.
import type {
  RemoteMessage,
  RemoteReasoningStep,
  RemoteSessionDetail,
  RemoteSessionSummary,
} from "../api/types";
import { isAssistantTurn } from "./turnActivity";

export interface ReasoningTurnModel {
  messageID: string;
  sessionID: string;
  turnNumber: number;
  author: string;
  createdAt?: number;
  completedAt?: number;
  isStreaming: boolean;
  inlineSteps: RemoteReasoningStep[];
  reasoningBytes: number;
  liveRevisionKey: string;
}

export function inlineReasoningSteps(message: RemoteMessage): RemoteReasoningStep[] {
  const fromHost = Array.isArray(message.reasoning)
    ? message.reasoning.filter((s) => Boolean((s.title ?? "").trim() || (s.text ?? "").trim()))
    : [];
  if (fromHost.length) return fromHost;
  const thinking = (message.thinking ?? "").trim();
  if (thinking) return [{ title: "Reasoning", text: thinking, number: 1 }];
  if (Array.isArray(message.activityTimeline)) {
    const fromTimeline = message.activityTimeline
      .filter((e) => e.kind === "reasoning" && Boolean((e.title ?? "").trim() || (e.detail ?? "").trim()))
      .map((e, idx) => ({
        title: e.title ?? `Reasoning ${idx + 1}`,
        text: e.detail ?? "",
        number: e.stepNumber ?? (idx + 1),
      }));
    if (fromTimeline.length) return fromTimeline;
  }
  return [];
}

export function hasTurnReasoning(message: RemoteMessage): boolean {
  if (!isAssistantTurn(message)) return false;
  if ((message.reasoningBytes ?? 0) > 0) return true;
  return inlineReasoningSteps(message).length > 0;
}

export function extractReasoningTurns(session: RemoteSessionSummary | RemoteSessionDetail | null): ReasoningTurnModel[] {
  if (!session || !("messages" in session) || !Array.isArray(session.messages)) return [];
  const messages = session.messages;
  const liveID = session.isStreaming ? [...messages].reverse().find(isAssistantTurn)?.id ?? null : null;
  const turns: ReasoningTurnModel[] = [];
  let num = 0;
  for (const msg of messages) {
    if (!hasTurnReasoning(msg)) continue;
    num += 1;
    const steps = inlineReasoningSteps(msg);
    const bytes = msg.reasoningBytes ?? 0;
    const inlineChars = steps.reduce((acc, s) => acc + (s.title?.length ?? 0) + (s.text?.length ?? 0), 0);
    const streaming = msg.id === liveID;
    turns.push({
      messageID: msg.id,
      sessionID: session.id,
      turnNumber: num,
      author: msg.author || (session.isCantripHome ? "Cantrip Home" : "Assistant"),
      createdAt: msg.createdAt,
      completedAt: msg.completedAt,
      isStreaming: streaming,
      inlineSteps: steps,
      reasoningBytes: bytes,
      liveRevisionKey: `${msg.id}|${streaming ? 1 : 0}|${bytes}|${steps.length}|${inlineChars}`,
    });
  }
  return turns;
}

export function reasoningChipSummary(message: RemoteMessage, streaming: boolean): string {
  const steps = inlineReasoningSteps(message);
  if (streaming) {
    const latest = [...steps].reverse().find((s) => Boolean((s.title ?? "").trim()));
    if (latest?.title?.trim()) return latest.title.trim();
  }
  const count = Math.max(steps.length, (message.reasoningBytes ?? 0) > 0 ? 1 : 0);
  if (count === 1) {
    const title = (steps[0]?.title ?? "").trim();
    if (title && title.toLowerCase() !== "reasoning") return title;
  }
  return `${count} ${count === 1 ? "step" : "steps"}`;
}

export function reasoningPlainCopyText(steps: RemoteReasoningStep[]): string {
  return steps
    .map((step, index) => {
      const num = step.number ?? (index + 1);
      const title = (step.title ?? "").trim();
      const body = (step.text ?? "").trim();
      if (title && body) return `${num}. ${title}\n${body}`;
      if (body) return body;
      return title ? `${num}. ${title}` : "";
    })
    .filter(Boolean)
    .join("\n\n");
}
