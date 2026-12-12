// Harness Efficiency Telemetry & Deterministic Eval Scoreboard for Windows Electron Gateway.
// Strictly real data from `/api/v1/telemetry/summary`, `/api/v1/eval/latest`, and `/api/v1/eval/run`.
import { type JSX } from "preact";
import { useEffect, useState } from "preact/hooks";
import { api } from "../../api/client";
import type {
  HarnessEvalLatestPayload,
  HarnessEvalReport,
  HarnessTelemetrySummary,
} from "../../api/types";
import { FormRow, FormSection, Sheet } from "../kit";
import { Loading, Warning, useAlive } from "./common";
import { errorText } from "./sheetLogic";
import {
  formatEfficiencyDuration,
  formatEfficiencyPercent,
  formatEfficiencyTokens,
} from "../../state/efficiencyFormat";

export function EfficiencySheet(props: { onClose: () => void }): JSX.Element {
  const alive = useAlive();
  const [days, setDays] = useState(7);
  const [groupBy, setGroupBy] = useState<"model" | "tab" | "hook">("model");
  const [summary, setSummary] = useState<HarnessTelemetrySummary | null>(null);
  const [evalReport, setEvalReport] = useState<HarnessEvalReport | null>(null);
  const [loading, setLoading] = useState(false);
  const [runningEvals, setRunningEvals] = useState(false);
  const [err, setErr] = useState<string | null>(null);

  const loadSummary = async (d = days, by = groupBy) => {
    setLoading(true);
    setErr(null);
    try {
      const data = await api<HarnessTelemetrySummary>(`/api/v1/telemetry/summary?days=${d}&by=${by}`);
      if (alive.current) setSummary(data);
    } catch (e) {
      if (alive.current) setErr(errorText(e));
    } finally {
      if (alive.current) setLoading(false);
    }
  };

  useEffect(() => {
    void loadSummary(days, groupBy);
  }, [days, groupBy]);

  useEffect(() => {
    api<HarnessEvalLatestPayload>("/api/v1/eval/latest")
      .then((payload) => {
        if (!alive.current) return;
        setEvalReport(payload.report ?? null);
        setRunningEvals(Boolean(payload.running));
      })
      .catch(() => {});
  }, []);

  const runEvals = async () => {
    if (runningEvals) return;
    setRunningEvals(true);
    setErr(null);
    try {
      const report = await api<HarnessEvalReport>("/api/v1/eval/run", {
        method: "POST",
        body: { suite: "all" },
      });
      if (alive.current) setEvalReport(report);
    } catch (e) {
      if (alive.current) setErr(errorText(e));
    } finally {
      if (alive.current) setRunningEvals(false);
    }
  };

  const isEmpty =
    summary !== null &&
    summary.turnCount === 0 &&
    summary.handoffCount === 0 &&
    summary.hookEvaluations === 0 &&
    summary.specialistConsultCount === 0;

  return (
    <Sheet
      title="Efficiency & Evals"
      width={680}
      onClose={props.onClose}
      footer={
        <>
          <button type="button" class="btn primary" disabled={runningEvals} onClick={() => void runEvals()}>
            {runningEvals ? "Running Evals..." : "Run Evals"}
          </button>
          <button type="button" class="btn" onClick={props.onClose}>Done</button>
        </>
      }
    >
      <FormSection header="Period & Controls">
        <FormRow label="Window">
          <div style="display:flex;gap:6px">
            {[7, 14, 30].map((d) => (
              <button
                key={d}
                type="button"
                class={`btn${days === d ? " primary" : ""}`}
                onClick={() => setDays(d)}
              >
                {d}d
              </button>
            ))}
          </div>
        </FormRow>
        {summary ? (
          <FormRow label="Updated">
            <span class="sh-value">{new Date(summary.generatedAt).toLocaleTimeString()} · Real local telemetry</span>
          </FormRow>
        ) : null}
      </FormSection>

      {err ? <Warning>{err}</Warning> : null}
      {loading && !summary ? <Loading text="Loading harness telemetry..." /> : null}

      {isEmpty ? (
        <FormSection header="No telemetry in this period">
          <FormRow>
            <span class="sh-footnote">
              No turns, handoffs, or hook evaluations were recorded in the last {days} days. You can run the Deterministic Eval Suite right now.
            </span>
          </FormRow>
        </FormSection>
      ) : null}

      {summary ? (
        <>
          <FormSection header="Efficiency Scoreboard">
            <FormRow label="Tokens & Cache Hit">
              <span class="sh-value" style="font-variant-numeric:tabular-nums">
                {formatEfficiencyTokens(summary.totalInputTokens, summary.totalOutputTokens)}
                {" · "}
                {formatEfficiencyPercent(summary.cacheHitRate) ??
                  (summary.turnCount === 0 ? "No telemetry" : "Not recorded by backend")}
              </span>
            </FormRow>
            <FormRow label="Median Wall Time">
              <span class="sh-value" style="font-variant-numeric:tabular-nums">
                {formatEfficiencyDuration(summary.medianWallClockMS) ?? "Not enough data"}
                {summary.p95WallClockMS ? ` (p95 ${formatEfficiencyDuration(summary.p95WallClockMS)})` : ""}
              </span>
            </FormRow>
            <FormRow label="Turns / Handoff">
              <span class="sh-value" style="font-variant-numeric:tabular-nums">
                {summary.avgTurnsToDone !== null && summary.avgTurnsToDone !== undefined
                  ? `${summary.avgTurnsToDone.toFixed(1)} (${summary.handoffCount} handoffs)`
                  : "Not enough data"}
              </span>
            </FormRow>
            <FormRow label="Done-When 1st-Pass">
              <span class="sh-value" style="font-variant-numeric:tabular-nums">
                {formatEfficiencyPercent(summary.doneWhenFirstPassRate)
                  ? `${formatEfficiencyPercent(summary.doneWhenFirstPassRate)} (${summary.doneWhenFirstPassCount}/${summary.doneWhenCheckedCount})`
                  : "Not enough data"}
              </span>
            </FormRow>
            <FormRow label="Hook Catch Rate">
              <span class="sh-value" style="font-variant-numeric:tabular-nums">
                {formatEfficiencyPercent(summary.hookCatchRate)
                  ? `${formatEfficiencyPercent(summary.hookCatchRate)} (${summary.hookCatches}/${summary.hookEvaluations})`
                  : "Not enough data"}
              </span>
            </FormRow>
            <FormRow label="Fallbacks & Consults">
              <span class="sh-value" style="font-variant-numeric:tabular-nums">
                {formatEfficiencyPercent(summary.fallbackRate) ?? "Not enough data"}
                {` · ${summary.fallbackTurnCount} fallbacks · ${summary.specialistConsultCount} consults`}
              </span>
            </FormRow>
          </FormSection>

          <FormSection header="Breakdown">
            <FormRow label="Group by">
              <div style="display:flex;gap:6px">
                {(["model", "tab", "hook"] as const).map((by) => (
                  <button
                    key={by}
                    type="button"
                    class={`btn${groupBy === by ? " primary" : ""}`}
                    onClick={() => setGroupBy(by)}
                  >
                    {by === "model" ? "By Model" : by === "tab" ? "By Tab" : "By Hook"}
                  </button>
                ))}
              </div>
            </FormRow>
            {groupBy === "model" ? (
              summary.byModel.length === 0 ? (
                <FormRow><span class="sh-footnote">No model turns recorded in the last {days} days.</span></FormRow>
              ) : (
                summary.byModel.map((row) => (
                  <FormRow key={`${row.backend}:${row.model}`} label={`${row.backend} · ${row.model}`}>
                    <span class="sh-value" style="font-variant-numeric:tabular-nums">
                      {row.turns} turns · cache {formatEfficiencyPercent(row.cacheHitRate) ?? "n/a"} · median {formatEfficiencyDuration(row.medianWallClockMS) ?? "n/a"}
                    </span>
                  </FormRow>
                ))
              )
            ) : groupBy === "tab" ? (
              summary.byTab.length === 0 ? (
                <FormRow><span class="sh-footnote">No tab telemetry recorded in the last {days} days.</span></FormRow>
              ) : (
                summary.byTab.map((row) => (
                  <FormRow key={row.tabKey} label={`${row.tabKey} (${row.tabKind})`}>
                    <span class="sh-value" style="font-variant-numeric:tabular-nums">
                      {row.turns} turns · {row.handoffs} handoffs · 1st-pass {formatEfficiencyPercent(row.doneWhenFirstPassRate) ?? "n/a"}
                    </span>
                  </FormRow>
                ))
              )
            ) : summary.byHook.length === 0 ? (
              <FormRow><span class="sh-footnote">No hook evaluations recorded in the last {days} days.</span></FormRow>
            ) : (
              summary.byHook.map((row) => (
                <FormRow key={`${row.hookEvent}:${row.hookKey}`} label={`${row.hookEvent} · ${row.hookKey}`}>
                  <span class={row.lowROI ? "sh-warning" : "sh-value"} style="font-variant-numeric:tabular-nums">
                    {row.evaluations} evals · {row.catches} catches ({formatEfficiencyPercent(row.catchRate)})
                    {row.lowROI ? " · Low ROI" : ""}
                  </span>
                </FormRow>
              ))
            )}
          </FormSection>
        </>
      ) : null}

      <FormSection header="Deterministic Eval Suite">
        {evalReport ? (
          <>
            <FormRow label="Last Run">
              <span class={evalReport.passed ? "sh-value" : "sh-warning"} style="font-variant-numeric:tabular-nums">
                {evalReport.passed ? "PASS" : "FAIL"} · {evalReport.passedCount}/{evalReport.cases.length} ({evalReport.durationMS}ms)
              </span>
            </FormRow>
            {evalReport.cases.map((c) => (
              <FormRow key={c.id} label={`${c.passed ? "✓" : "✗"} [${c.suite}] ${c.label}`}>
                <span class={c.passed ? "sh-footnote" : "sh-warning"}>{c.detail}</span>
              </FormRow>
            ))}
          </>
        ) : (
          <FormRow>
            <span class="sh-footnote">
              Not run yet. Click Run Evals to verify policy rules, Seatbelt kernel EPERM isolation, hooks, and Home protocol bloat ceilings.
            </span>
          </FormRow>
        )}
      </FormSection>
    </Sheet>
  );
}
