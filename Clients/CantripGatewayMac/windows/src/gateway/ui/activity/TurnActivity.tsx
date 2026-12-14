// Option 1 single quiet Activity strip + right Inspector -> Activity timeline for Windows Gateway.
import type { JSX } from "preact";
import { useEffect, useState } from "preact/hooks";
import type {
  RemoteHandoffResult,
  RemoteReasoningStep,
  RemoteTurnActivityEvent,
} from "../../api/types";
import { now } from "../../state/clock";
import * as nav from "../../state/nav";
import * as remote from "../../state/remote";
import {
  activitySummaryParts,
  buildTurnActivityModel,
  foldTurnConsultations,
  formatActivityClock,
  formatLiveDuration,
  isAssistantTurn,
  isTimelineEventActive,
  standaloneConsultationModel,
  type ActivityFilter,
  type TurnActivityModel,
} from "../../state/turnActivity";
import { Icon } from "../icons";
import { Spinner } from "../kit";
import { Markdown } from "../transcript/Markdown";

export {
  activitySummaryParts,
  buildTurnActivityModel,
  foldTurnConsultations,
  formatActivityClock,
  standaloneConsultationModel,
  type TurnActivityModel,
};

export function TurnActivityStrip(props: {
  model: TurnActivityModel;
  selected: boolean;
  onOpen: () => void;
}): JSX.Element {
  const { model, selected, onOpen } = props;
  const nowSec = model.isRunning ? now.value / 1000 : undefined;
  const parts = activitySummaryParts(model, nowSec);
  const pct = Math.round(Math.max(0.2, Math.min(1, model.progressFraction ?? 0.56)) * 100);

  return (
    <button
      type="button"
      class={`turn-activity-strip${selected ? " selected" : ""}`}
      data-id={`activity.strip.${model.messageID}`}
      aria-label={`Activity: ${parts.map((p) => p.text).join(", ")}`}
      onClick={onOpen}
    >
      <span class={`turn-activity-glyph ${model.isRunning ? "running" : model.needsInput ? "input" : model.hasUnresolvedFailure ? "failed" : "done"}`} aria-hidden="true">
        {model.isRunning ? <Spinner size="small" /> : model.needsInput ? "?" : model.hasUnresolvedFailure ? "×" : "✓"}
      </span>
      <span class="turn-activity-label">Activity</span>
      {parts.length ? (
        <>
          <span class="turn-activity-sep" aria-hidden="true">·</span>
          <span class="turn-activity-summary">
            {parts.map((p, idx) => (
              <span key={idx}>
                {idx > 0 ? <span class="turn-activity-sep" aria-hidden="true"> · </span> : null}
                <span class={`tone-${p.tone}`}>{p.text}</span>
              </span>
            ))}
          </span>
        </>
      ) : null}
      <span class="turn-activity-right">
        {model.totalItems > 0 ? <span>{model.totalItems} {model.totalItems === 1 ? "item" : "items"}</span> : null}
        <span aria-hidden="true">›</span>
      </span>
      {model.isRunning ? (
        <span class="turn-activity-progress" aria-hidden="true">
          <span class="turn-activity-progress-bar" style={{ width: `${pct}%` }} />
        </span>
      ) : null}
    </button>
  );
}

// MARK: - Inspector -> Activity Segment

export function ActivityInspectorSegment(): JSX.Element {
  const session = remote.selectedSession.value;
  const [filter, setFilter] = useState<ActivityFilter>("timeline");
  const [showFullDetails, setShowFullDetails] = useState(true);
  const [expanded, setExpanded] = useState<Set<string>>(() => new Set());
  const [collapsed, setCollapsed] = useState<Set<string>>(() => new Set());
  const [loadedReasoning, setLoadedReasoning] = useState<Record<string, RemoteReasoningStep[]>>({});
  const [loadedStep, setLoadedStep] = useState<Record<string, { input?: string; output?: string }>>({});
  const nowSec = now.value / 1000;

  const messages = (session && "messages" in session && Array.isArray(session.messages)) ? session.messages : [];
  const folded = foldTurnConsultations(messages);
  const liveID = session?.isStreaming ? [...messages].reverse().find(isAssistantTurn)?.id ?? null : null;

  const turns: TurnActivityModel[] = [];
  if (session) {
    for (const msg of messages) {
      if (isAssistantTurn(msg)) {
        const m = buildTurnActivityModel(msg, folded.byOwner.get(msg.id) ?? [], session, msg.id === liveID);
        if (m.hasActivity) turns.push(m);
      } else if (msg.role === "handoff" && msg.handoffResult?.kind === "ask" && !folded.foldedIDs.has(msg.id)) {
        turns.push(standaloneConsultationModel(msg, msg.handoffResult, session.id));
      }
    }
  }

  let idx = turns.findIndex((t) => t.messageID === nav.inspectedActivityMessageID.value);
  if (idx < 0) idx = turns.length - 1;
  const model = turns[idx] ?? null;

  // Automatically fetch full reasoning & tool step details when Full details mode is active.
  useEffect(() => {
    if (!showFullDetails || !model) return;
    let cancelled = false;
    if (model.reasoningBytes > 0 && (!loadedReasoning[model.messageID] || model.isLive)) {
      void remote.reasoningSteps(model.sessionID, model.messageID, model.isLive)
        .then((steps) => {
          if (!cancelled) setLoadedReasoning((prev) => ({ ...prev, [model.messageID]: steps }));
        })
        .catch(() => { /* fallback to existing detail */ });
    }
    for (const ev of model.timeline) {
      if ((ev.kind === "step" || ev.kind === "build") && ev.activityID && ev.detailBytes) {
        const key = `${model.messageID}:${ev.activityID}`;
        if (!loadedStep[key]) {
          void remote.stepDetail(model.sessionID, model.messageID, ev.activityID)
            .then((step) => {
              if (!cancelled && step) setLoadedStep((prev) => ({ ...prev, [key]: step }));
            })
            .catch(() => { /* fallback to existing detail */ });
        }
      }
    }
    return () => { cancelled = true; };
  }, [showFullDetails, model?.messageID, model?.reasoningBytes, model?.timeline.length, model?.isLive]);

  if (!session) {
    return <div class="insp-empty padded">Open a chat or project tab to inspect turn activity.</div>;
  }

  if (!model) {
    return (
      <div class="inspector-scroll" data-id="inspector.activity">
        <div class="insp-empty padded">
          No turn activity yet. Click any turn’s Activity or Reasoning strip to inspect its chronological reasoning, tool steps, build logs, and consultations.
        </div>
      </div>
    );
  }

  const hiddenResolved = new Set(model.resolvedFailed.map((e) => e.id));
  const mergedTimeline: RemoteTurnActivityEvent[] = [...model.timeline];
  const fetchedReasoning = loadedReasoning[model.messageID] ?? [];
  if (fetchedReasoning.length > 0) {
    let seq = mergedTimeline.reduce((m, e) => Math.max(m, e.sequence || 0), 0) + 1;
    fetchedReasoning.forEach((step, i) => {
      const num = step.number ?? i + 1;
      const eid = `reasoning:${num}`;
      const ex = mergedTimeline.find((e) => e.id === eid);
      if (ex) {
        if (!ex.detail && step.text) ex.detail = step.text;
        if (!ex.title && step.title) ex.title = step.title;
      } else {
        mergedTimeline.push({
          id: eid,
          kind: "reasoning",
          title: step.title || `Reasoning ${num}`,
          detail: step.text || undefined,
          state: model.isLive && i === fetchedReasoning.length - 1 ? "running" : "completed",
          startedAt: step.timestamp,
          finishedAt: step.timestamp,
          timelineAt: step.timestamp ?? model.createdAt ?? 0,
          sequence: seq++,
          stepNumber: num,
        });
      }
    });
    mergedTimeline.sort((a, b) => (a.timelineAt - b.timelineAt) || (a.sequence - b.sequence));
  }
  const mergedSteps = mergedTimeline.filter((e) => e.kind === "step" || e.kind === "subagent" || e.kind === "reasoning" || e.kind === "note");

  function openTranscript(ev: RemoteTurnActivityEvent): void {
    const raw = model!.rawCardsByID.get(ev.id);
    const result: RemoteHandoffResult = raw ?? {
      delegationID: ev.delegationID || ev.id,
      tabID: ev.tabID || "",
      tabTitle: ev.agentName || ev.title,
      summary: ev.detail || "",
      state: (ev.state as RemoteHandoffResult["state"]) || "completed",
      detail: ev.fullOutput || ev.detail || "",
      fullOutput: ev.fullOutput || ev.detail || "",
      startedAt: ev.startedAt ?? ev.timelineAt,
      updatedAt: ev.finishedAt ?? ev.startedAt ?? ev.timelineAt,
      finishedAt: ev.finishedAt,
      kind: ev.isAsk ? "ask" : undefined,
      isAgent: true,
    };
    nav.sheet.value = { kind: "agentOutput", result };
  }

  function isEventOpen(ev: RemoteTurnActivityEvent): boolean {
    return showFullDetails ? !collapsed.has(ev.id) : expanded.has(ev.id);
  }

  async function toggleExpand(ev: RemoteTurnActivityEvent): Promise<void> {
    const currentlyOpen = isEventOpen(ev);
    if (showFullDetails) {
      const next = new Set(collapsed);
      if (currentlyOpen) next.add(ev.id);
      else next.delete(ev.id);
      setCollapsed(next);
      if (currentlyOpen) return;
    } else {
      const next = new Set(expanded);
      if (currentlyOpen) {
        next.delete(ev.id);
        setExpanded(next);
        return;
      }
      next.add(ev.id);
      setExpanded(next);
    }
    if (ev.kind === "reasoning" && model!.reasoningBytes > 0 && !loadedReasoning[model!.messageID]) {
      try {
        const steps = await remote.reasoningSteps(model!.sessionID, model!.messageID, model!.isLive);
        setLoadedReasoning((prev) => ({ ...prev, [model!.messageID]: steps }));
      } catch { /* fallback to existing detail */ }
    }
    if ((ev.kind === "step" || ev.kind === "build") && ev.activityID && ev.detailBytes) {
      const key = `${model!.messageID}:${ev.activityID}`;
      if (!loadedStep[key]) {
        try {
          const step = await remote.stepDetail(model!.sessionID, model!.messageID, ev.activityID);
          if (step) setLoadedStep((prev) => ({ ...prev, [key]: step }));
        } catch { /* fallback to existing detail */ }
      }
    }
  }

  const renderEventCard = (ev: RemoteTurnActivityEvent) => {
    const isOpen = isEventOpen(ev);
    const active = isTimelineEventActive(ev);
    const loadedStepData = ev.activityID ? loadedStep[`${model.messageID}:${ev.activityID}`] : undefined;
    const loadedStepR = ev.kind === "reasoning"
      ? loadedReasoning[model.messageID]?.find((s) => s.number === ev.stepNumber)
      : undefined;
    const detail = loadedStepR?.text || (ev.kind === "step" ? loadedStepData?.input : undefined) || ev.detail || "";
    const log = loadedStepData?.output || ev.logText || "";
    const dur = (active || ((ev.finishedAt ?? 0) - (ev.startedAt ?? 0) >= 1))
      ? formatLiveDuration(ev.startedAt, ev.finishedAt, active ? nowSec : undefined)
      : "";
    const clk = formatActivityClock(ev.finishedAt ?? ev.startedAt ?? ev.timelineAt);
    const kindLabel = ({ reasoning: "Reasoning", step: "Step", build: "Build", consultation: "Consult", subagent: "Subagent", note: "Note" } as const)[ev.kind] ?? "Activity";
    const pillCls = active ? "working" : ev.state === "failed" ? "failed" : ev.kind === "build" ? "passed" : "complete";
    const pillText = active ? (dur || "Working") : ev.state === "failed" ? ["Failed", dur].filter(Boolean).join(" · ") : [ev.kind === "build" ? "Passed" : "Complete", dur].filter(Boolean).join(" · ");

    return (
      <div key={ev.id} class="insp-act-card">
        <div class="insp-act-head">
          <span class={`turn-activity-glyph ${active ? "running" : ev.state === "failed" ? "failed" : ev.state === "needsInput" ? "input" : "done"}`} aria-hidden="true">
            {active ? <Spinner size="small" /> : ev.state === "failed" ? "×" : ev.state === "needsInput" ? "?" : ev.kind === "reasoning" ? "◈" : "✓"}
          </span>
          <span class="insp-act-title">{ev.title}</span>
          {ev.kind === "build" || ev.kind === "consultation" || active ? (
            <span class={`insp-act-pill ${pillCls}`}>{pillText}</span>
          ) : null}
        </div>
        <div class="insp-act-meta">
          {[kindLabel, clk, dur, ev.state === "failed" && ev.exitCode != null ? `exit ${ev.exitCode}` : ""].filter(Boolean).join(" · ")}
        </div>
        {!isOpen && ev.kind === "consultation" && detail ? <p class="insp-act-detail">{detail}</p> : null}
        <div class="insp-act-actions">
          {ev.kind === "consultation" && (ev.fullOutput || ev.detail) && !active ? (
            <button type="button" class="insp-link-btn" onClick={() => openTranscript(ev)}>Read ›</button>
          ) : (detail || log || (ev.kind === "reasoning" && model.reasoningBytes > 0) || ((ev.kind === "step" || ev.kind === "build") && Boolean(ev.activityID) && Boolean(ev.detailBytes))) ? (
            <button type="button" class="insp-link-btn" onClick={() => void toggleExpand(ev)}>
              {ev.kind === "build" ? (isOpen ? "Hide logs" : "Logs ›") : (isOpen ? "Hide" : "Details ›")}
            </button>
          ) : null}
        </div>
        {isOpen ? (
          <>
            {detail ? <p class="insp-act-detail">{detail}</p> : null}
            {log ? <pre class="insp-act-log">{log}</pre> : null}
          </>
        ) : null}
      </div>
    );
  };

  const resolvedSection = model.resolvedFailed.length > 0 ? (
    <details class="insp-act-resolved">
      <summary>{model.resolvedFailed.length} earlier failed {model.resolvedFailed.length === 1 ? "attempt" : "attempts"} (resolved)</summary>
      <div class="insp-act-list">{model.resolvedFailed.map(renderEventCard)}</div>
    </details>
  ) : null;

  return (
    <div class="inspector-scroll" data-id="inspector.activity">
      <div class="insp-act-turn-bar">
        <strong>{model.title}</strong>
        {model.createdAt ? <span class="mono-digits muted">{formatActivityClock(model.createdAt)}</span> : null}
        {model.isRunning ? <span class="insp-act-pill working">Working</span> : null}
        <span class="grow" />
        <button
          type="button"
          class="insp-link-btn"
          onClick={() => {
            setShowFullDetails((v) => !v);
            setCollapsed(new Set());
            setExpanded(new Set());
          }}
        >
          {showFullDetails ? "Compact" : "Full details"}
        </button>
        {turns.length > 1 ? (
          <span class="insp-act-nav">
            <button type="button" class="icon-btn" aria-label="Previous turn" disabled={idx === 0}
              onClick={() => { nav.inspectedActivityMessageID.value = turns[idx - 1].messageID; }}>
              <Icon name="chevron.left" size={12} />
            </button>
            <button type="button" class="icon-btn" aria-label="Next turn" disabled={idx >= turns.length - 1}
              onClick={() => { nav.inspectedActivityMessageID.value = turns[idx + 1].messageID; }}>
              <Icon name="chevron.right" size={12} />
            </button>
            {idx < turns.length - 1 ? (
              <button type="button" class="insp-link-btn" onClick={() => { nav.inspectedActivityMessageID.value = turns[turns.length - 1].messageID; }}>
                Latest
              </button>
            ) : null}
          </span>
        ) : null}
      </div>

      <div class="insp-act-filters" role="tablist" aria-label="Activity filter">
        {([
          ["timeline", "All", Math.max(0, mergedTimeline.length - model.resolvedFailed.length)],
          ["builds", "Builds", model.builds.length],
          ["agents", "Agents", model.consultations.length],
          ["steps", "Steps", mergedSteps.length],
        ] as const).map(([id, label, count]) => (
          <button
            key={id}
            type="button"
            role="tab"
            aria-selected={filter === id}
            class={`insp-act-filter${filter === id ? " active" : ""}`}
            onClick={() => setFilter(id)}
          >
            {count > 0 ? `${label} (${count})` : label}
          </button>
        ))}
      </div>

      {filter === "timeline" ? (
        <div class="insp-act-list">
          {mergedTimeline.filter((ev) => !hiddenResolved.has(ev.id)).map((ev) => (
            <div key={ev.id} class="insp-act-group">
              {renderEventCard(ev)}
              {ev.id === model.latestBuild?.id ? resolvedSection : null}
            </div>
          ))}
          {model.notesText.trim() ? (
            <details class="insp-act-resolved">
              <summary>Progress notes</summary>
              <div class="insp-act-notes"><Markdown text={model.notesText} remoteImages={false} /></div>
            </details>
          ) : null}
        </div>
      ) : filter === "builds" ? (
        <div class="insp-act-list">
          {!model.builds.length ? <div class="insp-empty">No builds or test runs in this turn.</div> : (
            <>
              {[...model.builds].reverse().filter((ev) => !hiddenResolved.has(ev.id)).map(renderEventCard)}
              {resolvedSection}
            </>
          )}
        </div>
      ) : filter === "agents" ? (
        <div class="insp-act-list">
          {!model.consultations.length ? <div class="insp-empty">No agent consultations in this turn.</div> : (() => {
            const grouped = new Map<string, RemoteTurnActivityEvent[]>();
            for (const c of model.consultations) {
              const key = c.agentName || c.title;
              const arr = grouped.get(key) ?? [];
              arr.push(c);
              grouped.set(key, arr);
            }
            return [...grouped.entries()].map(([name, runs]) => {
              const sorted = [...runs].sort((a, b) => (b.timelineAt || 0) - (a.timelineAt || 0));
              return (
                <div key={name} class="insp-act-card">
                  <div class="insp-act-head">
                    <span class="insp-act-title">@{name}</span>
                    <span class="muted mono-digits">{sorted.length} {sorted.length === 1 ? "run" : "runs"}</span>
                  </div>
                  {sorted.map((run, i) => {
                    const active = isTimelineEventActive(run);
                    const dur = formatLiveDuration(run.startedAt, run.finishedAt, active ? nowSec : undefined);
                    return (
                      <div key={run.id} class="insp-act-agent-run">
                        <span>Run {sorted.length - i} · {formatActivityClock(run.finishedAt ?? run.startedAt)}{dur ? ` (${dur})` : ""}</span>
                        <span class="grow" />
                        {(run.fullOutput || run.detail) && !active ? (
                          <button type="button" class="insp-link-btn" onClick={() => openTranscript(run)}>Read ›</button>
                        ) : active ? <span class="insp-act-pill working">Working</span> : null}
                      </div>
                    );
                  })}
                </div>
              );
            });
          })()}
        </div>
      ) : (
        <div class="insp-act-list">
          {!mergedSteps.length ? <div class="insp-empty">No reasoning or tool steps recorded yet.</div> : mergedSteps.map(renderEventCard)}
        </div>
      )}
    </div>
  );
}
