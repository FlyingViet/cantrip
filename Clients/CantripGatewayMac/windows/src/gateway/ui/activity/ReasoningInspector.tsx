// Dedicated Inspector -> Reasoning tab scoped to the currently open tab + subtle inline Reasoning chip.
import type { JSX } from "preact";
import { useEffect, useRef, useState } from "preact/hooks";
import type {
  RemoteMessage,
  RemoteReasoningStep,
} from "../../api/types";
import * as nav from "../../state/nav";
import * as remote from "../../state/remote";
import {
  extractReasoningTurns,
  hasTurnReasoning,
  inlineReasoningSteps,
  reasoningChipSummary,
  reasoningPlainCopyText,
  type ReasoningTurnModel,
} from "../../state/reasoningInspector";
import { formatActivityClock } from "../../state/turnActivity";
import { Icon } from "../icons";
import { Spinner } from "../kit";
import { Markdown } from "../transcript/Markdown";

export {
  extractReasoningTurns,
  hasTurnReasoning,
  inlineReasoningSteps,
  reasoningChipSummary,
  reasoningPlainCopyText,
  type ReasoningTurnModel,
};

export function TurnReasoningChip(props: {
  message: RemoteMessage;
  streaming: boolean;
  selected: boolean;
  onOpen: () => void;
}): JSX.Element {
  const { message, streaming, selected, onOpen } = props;
  const summary = reasoningChipSummary(message, streaming);
  return (
    <button
      type="button"
      class={`turn-reasoning-chip${selected ? " selected" : ""}`}
      data-id={`reasoning.chip.${message.id}`}
      aria-label={`Reasoning: ${summary}`}
      onClick={onOpen}
    >
      <span class="turn-reasoning-glyph" aria-hidden="true">
        {streaming ? <Spinner size="small" /> : <Icon name="sparkles" size={12} />}
      </span>
      <span class="turn-reasoning-label">Reasoning</span>
      {summary ? (
        <>
          <span class="turn-activity-sep" aria-hidden="true">·</span>
          <span class="turn-reasoning-summary">{summary}</span>
        </>
      ) : null}
      <span class="turn-reasoning-right">
        <span class={streaming ? "tone-live" : ""}>{streaming ? "Live" : "Read"}</span>
        <span aria-hidden="true">›</span>
      </span>
    </button>
  );
}

export function ReasoningInspectorSegment(): JSX.Element {
  const session = remote.selectedSession.value;
  const turns = extractReasoningTurns(session);
  const [loaded, setLoaded] = useState<Record<string, RemoteReasoningStep[]>>({});
  const [loading, setLoading] = useState<Record<string, boolean>>({});
  const [errors, setErrors] = useState<Record<string, string>>({});
  const [copiedID, setCopiedID] = useState<string | null>(null);
  const loadedKeysRef = useRef<Record<string, string>>({});
  const cardRefs = useRef<Record<string, HTMLDivElement | null>>({});

  const selectedID = nav.inspectedActivityMessageID.value;
  const activeTargetID = turns.some((t) => t.messageID === selectedID)
    ? selectedID
    : (turns[turns.length - 1]?.messageID ?? null);

  // Reset per-tab caches when switching sessions.
  const sessionID = session?.id ?? "";
  useEffect(() => {
    setLoaded({});
    setLoading({});
    setErrors({});
    loadedKeysRef.current = {};
  }, [sessionID]);

  // Automatically fetch full untruncated reasoning for any summarized or actively streaming turn.
  const revisionFingerprint = turns.map((t) => t.liveRevisionKey).join("||");
  useEffect(() => {
    let cancelled = false;
    for (const turn of turns) {
      if (turn.reasoningBytes <= 0) continue;
      if (loadedKeysRef.current[turn.messageID] === turn.liveRevisionKey) continue;
      loadedKeysRef.current[turn.messageID] = turn.liveRevisionKey;
      setLoading((prev) => ({ ...prev, [turn.messageID]: true }));
      void remote
        .reasoningSteps(turn.sessionID, turn.messageID, turn.isStreaming)
        .then((steps) => {
          if (cancelled) return;
          setLoaded((prev) => ({ ...prev, [turn.messageID]: steps }));
          setErrors((prev) => {
            if (!prev[turn.messageID]) return prev;
            const next = { ...prev };
            delete next[turn.messageID];
            return next;
          });
        })
        .catch((err: unknown) => {
          if (cancelled) return;
          delete loadedKeysRef.current[turn.messageID];
          const msg = err instanceof Error ? err.message : String(err);
          setErrors((prev) => ({ ...prev, [turn.messageID]: `Couldn't load full reasoning: ${msg}` }));
        })
        .finally(() => {
          if (!cancelled) {
            setLoading((prev) => ({ ...prev, [turn.messageID]: false }));
          }
        });
    }
    return () => {
      cancelled = true;
    };
  }, [sessionID, revisionFingerprint]);

  // Smoothly scroll directly to the focused turn when tapped from chat or updated live.
  useEffect(() => {
    if (!activeTargetID) return;
    const node = cardRefs.current[activeTargetID];
    if (node && typeof node.scrollIntoView === "function") {
      node.scrollIntoView({ block: "nearest", behavior: "smooth" });
    }
  }, [activeTargetID, turns.length]);

  if (!session) {
    return <div class="insp-empty padded" data-id="inspector.reasoning.empty">Open a chat or project tab to read model reasoning.</div>;
  }

  async function retryTurn(turn: ReasoningTurnModel): Promise<void> {
    delete loadedKeysRef.current[turn.messageID];
    setLoading((prev) => ({ ...prev, [turn.messageID]: true }));
    try {
      const steps = await remote.reasoningSteps(turn.sessionID, turn.messageID, turn.isStreaming);
      loadedKeysRef.current[turn.messageID] = turn.liveRevisionKey;
      setLoaded((prev) => ({ ...prev, [turn.messageID]: steps }));
      setErrors((prev) => {
        const next = { ...prev };
        delete next[turn.messageID];
        return next;
      });
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      setErrors((prev) => ({ ...prev, [turn.messageID]: `Couldn't load full reasoning: ${msg}` }));
    } finally {
      setLoading((prev) => ({ ...prev, [turn.messageID]: false }));
    }
  }

  async function copyTurn(turnID: string, steps: RemoteReasoningStep[]): Promise<void> {
    const text = reasoningPlainCopyText(steps);
    if (!text) return;
    try {
      await navigator.clipboard.writeText(text);
      setCopiedID(turnID);
    } catch { /* clipboard unavailable in headless tests */ }
  }

  return (
    <div class="inspector-scroll insp-reasoning-root" data-id="inspector.reasoning.root">
      <div class="insp-act-turn-bar">
        <span class="insp-act-turn-title">
          <strong>{session.title}</strong>
          <span class="muted">
            {turns.length ? `${turns.length} ${turns.length === 1 ? "turn" : "turns"}` : "Current tab"}
          </span>
          {session.isStreaming ? <span class="insp-act-pill working">Thinking</span> : null}
        </span>
        {turns.length > 1 && activeTargetID !== turns[turns.length - 1].messageID ? (
          <button
            type="button"
            class="insp-link-btn"
            data-id="inspector.reasoning.latest"
            onClick={() => { nav.inspectedActivityMessageID.value = turns[turns.length - 1].messageID; }}
          >
            Latest
          </button>
        ) : null}
      </div>

      {!turns.length ? (
        <div class="insp-empty" data-id="inspector.reasoning.empty">
          No reasoning recorded in this tab yet. When a model shares its thinking, the full untruncated text appears here turn by turn — including live streaming updates.
        </div>
      ) : (
        <div class="insp-reasoning-list">
          {turns.map((turn) => {
            const focused = activeTargetID === turn.messageID;
            const steps = remote.mergedReasoning(turn.inlineSteps, loaded[turn.messageID]);
            const isLoading = Boolean(loading[turn.messageID]) && steps.every((s) => !(s.text ?? "").trim());
            const error = errors[turn.messageID];
            const clock = formatActivityClock(turn.completedAt ?? turn.createdAt);
            const copyable = Boolean(reasoningPlainCopyText(steps));

            return (
              <div
                key={turn.messageID}
                ref={(el) => { cardRefs.current[turn.messageID] = el; }}
                class={`insp-reasoning-turn${focused ? " focused" : ""}`}
                data-id={`inspector.reasoning.turn.${turn.messageID}`}
              >
                <div class="insp-reasoning-turn-head">
                  <span class="insp-reasoning-turn-meta">
                    <strong>Turn {turn.turnNumber}</strong>
                    <span class="turn-activity-sep">·</span>
                    <span>{turn.author}</span>
                    {clock ? (
                      <>
                        <span class="turn-activity-sep">·</span>
                        <span class="mono-digits">{clock}</span>
                      </>
                    ) : null}
                  </span>
                  <span class="insp-reasoning-turn-actions">
                    {turn.isStreaming ? <span class="insp-act-pill working">Live</span> : null}
                    {copyable ? (
                      <button
                        type="button"
                        class="insp-link-btn"
                        aria-label={`Copy Turn ${turn.turnNumber} reasoning`}
                        onClick={() => void copyTurn(turn.messageID, steps)}
                      >
                        {copiedID === turn.messageID ? "Copied" : "Copy"}
                      </button>
                    ) : null}
                  </span>
                </div>

                {isLoading ? (
                  <div class="insp-reasoning-loading">
                    <Spinner size="small" />
                    <span>Loading full reasoning…</span>
                  </div>
                ) : null}

                {error ? (
                  <div class="insp-reasoning-error">
                    <span>{error}</span>
                    <button type="button" class="insp-link-btn" onClick={() => void retryTurn(turn)}>Retry</button>
                  </div>
                ) : null}

                <div class="insp-reasoning-steps">
                  {steps.map((step, idx) => {
                    const num = step.number ?? (idx + 1);
                    const title = (step.title ?? "").trim();
                    const body = (step.text ?? "").trim();
                    const showHeading = Boolean(title) && !(steps.length === 1 && title.toLowerCase() === "reasoning" && Boolean(body));
                    return (
                      <div key={`${num}-${idx}`} class="insp-reasoning-step">
                        {showHeading ? (
                          <div class="insp-reasoning-step-head">
                            <span class="insp-reasoning-step-num mono-digits">{num}.</span>
                            <span class="insp-reasoning-step-title">{title}</span>
                          </div>
                        ) : null}
                        {body ? (
                          <div class="insp-reasoning-body">
                            <Markdown text={body} remoteImages={false} />
                          </div>
                        ) : null}
                      </div>
                    );
                  })}
                </div>
              </div>
            );
          })}
        </div>
      )}
    </div>
  );
}
