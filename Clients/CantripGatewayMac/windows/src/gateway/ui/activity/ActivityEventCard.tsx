// One row of the Inspector -> Activity timeline. Tool steps and builds show their title, tool chip, time and
// duration; their Input and Output/Log stay folded behind a per-step disclosure (header or "Details" button).
import type { JSX } from "preact";
import type { RemoteTurnActivityEvent } from "../../api/types";
import { formatActivityClock, formatLiveDuration, isTimelineEventActive } from "../../state/turnActivity";
import { Spinner } from "../kit";

const FAILURE_SUMMARY_MAX = 160;

/** Tool steps and builds fold their raw Input/Output behind a disclosure; other kinds keep their text visible. */
export function isToolEvent(ev: Pick<RemoteTurnActivityEvent, "kind">): boolean {
  return ev.kind === "step" || ev.kind === "build";
}

/**
 * One-line summary of a failed step: the last line that reads like an error, else the last non-empty line
 * (where tools print the failure), cut to `max` characters with an ellipsis. Same rule as
 * CantripStepDetailPolicy.errorSummary (iOS/Mac) and webStepErrorSummary (web).
 */
export function stepFailureSummary(text: string | undefined, max = FAILURE_SUMMARY_MAX): string {
  const lines = (text ?? "").split(/\r?\n/).map((l) => l.trim()).filter((l) => l && l !== "{" && l !== "}");
  const line = [...lines].reverse().find((l) => /error|fail|fatal|exception/i.test(l)) ?? lines.at(-1) ?? "";
  return line.length > max ? `${line.slice(0, max - 1)}…` : line;
}

export interface ActivityEventCardProps {
  ev: RemoteTurnActivityEvent;
  /** Details shown: Input/Output for tool steps, the narrative for reasoning. */
  open: boolean;
  /** Reasoning narrative, a consultation's summary, or a tool step's input. */
  detail: string;
  /** A tool step's output or a build log. */
  log: string;
  /** There is something to show (or fetch) behind the disclosure. */
  expandable: boolean;
  /** The step's Input/Output is being fetched. */
  loading?: boolean;
  /** Seconds since the epoch, for live durations. */
  nowSec?: number;
  onToggle: () => void;
  /** Opens a finished consultation's transcript. */
  onRead?: () => void;
}

export function ActivityEventCard(props: ActivityEventCardProps): JSX.Element {
  const { ev, open, detail, log, expandable, loading, nowSec, onToggle, onRead } = props;
  const active = isTimelineEventActive(ev);
  const tool = isToolEvent(ev);
  const failed = ev.state === "failed";
  const dur = (active || ((ev.finishedAt ?? 0) - (ev.startedAt ?? 0) >= 1))
    ? formatLiveDuration(ev.startedAt, ev.finishedAt, active ? nowSec : undefined)
    : "";
  const clk = formatActivityClock(ev.finishedAt ?? ev.startedAt ?? ev.timelineAt);
  const kindLabel = ({ reasoning: "Reasoning", step: "Step", build: "Build", consultation: "Consult", subagent: "Subagent", note: "Note" } as const)[ev.kind] ?? "Activity";
  const pillCls = active ? "working" : failed ? "failed" : ev.kind === "build" ? "passed" : "complete";
  const pillText = active ? (dur || "Working") : failed ? ["Failed", dur].filter(Boolean).join(" · ") : [ev.kind === "build" ? "Passed" : "Complete", dur].filter(Boolean).join(" · ");
  const toolChip = tool ? (ev.toolName || "").trim() : "";
  const failure = tool && failed && !open ? stepFailureSummary(log || detail) : "";
  const disclosure = tool && expandable;
  const detailsID = `insp-act-details-${ev.id.replace(/[^A-Za-z0-9_-]/g, "_")}`;

  const headContent = (
    <>
      <span class={`turn-activity-glyph ${active ? "running" : failed ? "failed" : ev.state === "needsInput" ? "input" : "done"}`} aria-hidden="true">
        {active ? <Spinner size="small" /> : failed ? "×" : ev.state === "needsInput" ? "?" : ev.kind === "reasoning" ? "◈" : "✓"}
      </span>
      <span class="insp-act-title">{ev.title}</span>
      {toolChip ? <span class="insp-act-chip">{toolChip}</span> : null}
      {ev.kind === "build" || ev.kind === "consultation" || active ? (
        <span class={`insp-act-pill ${pillCls}`}>{pillText}</span>
      ) : null}
      {disclosure ? <span class={`insp-act-chevron${open ? " open" : ""}`} aria-hidden="true">›</span> : null}
    </>
  );

  return (
    <div class={`insp-act-card${tool ? " tool" : ""}`} data-id={`activity.event.${ev.id}`}>
      {disclosure ? (
        <div
          class="insp-act-head clickable"
          role="button"
          tabIndex={0}
          aria-expanded={open}
          aria-controls={detailsID}
          onClick={onToggle}
          onKeyDown={(e) => {
            if (e.key === "Enter" || e.key === " ") {
              e.preventDefault();
              onToggle();
            }
          }}
        >
          {headContent}
        </div>
      ) : (
        <div class="insp-act-head">{headContent}</div>
      )}
      <div class="insp-act-meta">
        {[kindLabel, clk, dur, failed && ev.exitCode != null ? `exit ${ev.exitCode}` : ""].filter(Boolean).join(" · ")}
      </div>
      {failure ? <p class="insp-act-failure" title={failure}>{failure}</p> : null}
      {!open && ev.kind === "consultation" && detail ? <p class="insp-act-detail">{detail}</p> : null}
      <div class="insp-act-actions">
        {ev.kind === "consultation" && (ev.fullOutput || ev.detail) && !active && onRead ? (
          <button type="button" class="insp-link-btn" onClick={onRead}>Read ›</button>
        ) : expandable ? (
          <button
            type="button"
            class="insp-link-btn"
            aria-expanded={open}
            aria-controls={tool ? detailsID : undefined}
            onClick={onToggle}
          >
            {ev.kind === "build" ? (open ? "Hide logs" : "Logs ›") : (open ? "Hide" : "Details ›")}
          </button>
        ) : null}
      </div>
      {open ? (
        tool ? (
          <div class="insp-act-io" id={detailsID}>
            {detail ? (
              <div class="insp-act-io-block">
                <div class="insp-act-io-label">Input</div>
                <pre class="insp-act-log">{detail}</pre>
              </div>
            ) : null}
            {log ? (
              <div class="insp-act-io-block">
                <div class="insp-act-io-label">{ev.kind === "build" ? "Log" : "Output"}</div>
                <pre class="insp-act-log">{log}</pre>
              </div>
            ) : null}
            {!detail && !log ? <p class="insp-act-detail muted">{loading ? "Loading details…" : "No input or output recorded."}</p> : null}
          </div>
        ) : (
          <>
            {detail ? <p class="insp-act-detail">{detail}</p> : null}
            {log ? <pre class="insp-act-log">{log}</pre> : null}
          </>
        )
      ) : null}
    </div>
  );
}
