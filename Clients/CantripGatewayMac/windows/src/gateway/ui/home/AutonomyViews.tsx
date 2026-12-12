// Goal-Driven Autonomy views matching CantripAutonomyViews.swift (Decisions Queue, Goals & KPIs, Resource Leases).
import type { JSX } from "preact";
import { signal } from "@preact/signals";
import { useEffect, useState } from "preact/hooks";
import { api, pathComponent } from "../../api/client";
import type { CantripGoal, EventTriggerItem, GoalDecision, GoalDecisionOption, GoalMilestone, GoalTelemetrySnapshot, ResourceLease } from "../../api/types";
import { now } from "../../state/clock";
import {
  activeGoalsCount, canDecisionAutoDefault, canPauseGoal, canResumeGoal, decisionCountdownMinutes, formatAutonomyStatus,
  formatDeltaPercent, formatTelemetryValue, goalProgressFraction, goalStatusTone, isGoalTerminal, latestGoalTelemetry,
  leaseRemainingLabel, pendingDecisionsOf,
} from "../../state/autonomy";
import * as remote from "../../state/remote";
import { Icon } from "../icons";
import { confirmDialog, Spinner, toast } from "../kit";
import { ErrorLine, SectionHeading } from "./parts";
import * as tasksNav from "./tasksNav";

const triggersListSignal = signal<EventTriggerItem[]>([]);
const triggersErrorSignal = signal<string | null>(null);

export function hasAutonomyContent(): boolean {
  const pending = pendingDecisionsOf(remote.homeDecisions.value);
  return (remote.homeDecisionsSupported.value && (pending.length > 0 || remote.homeDecisionsError.value !== null))
    || (remote.homeGoalsSupported.value && (remote.homeGoals.value.length > 0 || remote.homeGoalsError.value !== null))
    || (remote.homeLeasesSupported.value && (remote.homeLeases.value.length > 0 || remote.homeLeaseMemory.value !== null || remote.homeHardwareGates.value.length > 0 || remote.homeLeasesError.value !== null))
    || triggersListSignal.value.length > 0
    || triggersErrorSignal.value !== null;
}

// MARK: - Decisions Waiting (Non-Blocking 1-Tap Choice Queue)

export function DecisionsSection(): JSX.Element | null {
  const pending = pendingDecisionsOf(remote.homeDecisions.value);
  const error = remote.homeDecisionsError.value;
  if (!remote.homeDecisionsSupported.value || (!pending.length && !error)) return null;
  const nowMs = now.value;

  async function choose(decision: GoalDecision, option: GoalDecisionOption): Promise<void> {
    if (decision.riskLevel === "high") {
      const ok = await confirmDialog({
        title: "Confirm high-risk choice?",
        confirm: `Apply “${option.label}”`,
        destructive: true,
        message: `${decision.goalTitle}: ${decision.title}`,
      });
      if (!ok) return;
    }
    try {
      await remote.resolveDecision(decision.id, option.id, "Cantrip Windows");
    } catch (failure) {
      toast(`Couldn't apply choice: ${(failure as Error).message}`);
    }
  }

  return (
    <section class="hm-autonomy-section" aria-label="Decisions Waiting">
      <div class="hm-autonomy-head">
        <span class="hm-autonomy-title">Decisions Waiting</span>
        {pending.length > 0 ? (
          <span class="hm-autonomy-pill amber">
            <span class="hm-autonomy-dot amber" aria-hidden="true" />
            {pending.length} waiting
          </span>
        ) : null}
      </div>
      <ErrorLine text={error} class="hm-error-banner" />
      <div class="hm-autonomy-grid">
        {pending.map((item) => {
          const busy = remote.homeDecisionResolvingID.value === item.id;
          const milestoneTitle = remote.homeGoals.value
            .find((g) => g.id === item.goalID)?.milestones
            .find((m) => m.id === item.milestoneID)?.title ?? item.milestoneID;
          const recLabel = item.options.find((o) => o.id === item.recommendedOptionID)?.label
            ?? item.options[0]?.label ?? "default";
          const mins = decisionCountdownMinutes(item, nowMs);
          return (
            <article key={item.id} class={`hm-decision-card${item.riskLevel === "high" ? " high-risk" : ""}`}>
              <div class="hm-decision-meta">
                <Icon name="questionmark.circle" size={14} class={item.riskLevel === "high" ? "red" : "orange"} />
                <span class="hm-decision-goal truncate">{item.goalTitle}</span>
                <span class="grow" />
                <span class="hm-decision-scope truncate">Pauses {milestoneTitle} only</span>
              </div>
              <div class="hm-decision-title">{item.title}</div>
              {item.contextSummary ? <p class="hm-decision-context">{item.contextSummary}</p> : null}

              {canDecisionAutoDefault(item) ? (
                <div class="hm-risk-banner amber">
                  <Icon name="timer" size={12} />
                  <span>Low-risk auto-default: “{recLabel}” in {mins}m</span>
                </div>
              ) : item.riskLevel === "high" ? (
                <div class="hm-risk-banner red">
                  <Icon name="exclamationmark.triangle" size={12} />
                  <span>High risk · confirm before applying</span>
                </div>
              ) : item.riskLevel === "low" ? (
                <div class="hm-risk-note">
                  <Icon name="lock.shield.fill" size={12} />
                  <span>Low risk · reversible</span>
                </div>
              ) : (
                <div class="hm-risk-note">
                  <Icon name="lock.fill" size={12} />
                  <span>Requires explicit click · no auto-default</span>
                </div>
              )}

              <div class="hm-decision-options">
                {item.options.map((option) => {
                  const recommended = option.recommended === true || option.id === item.recommendedOptionID;
                  return (
                    <button key={option.id} type="button"
                      class={`hm-decision-opt${recommended ? " recommended" : ""}`}
                      disabled={busy}
                      onClick={() => void choose(item, option)}>
                      <Icon name={recommended ? "checkmark.circle" : "circle"} size={14} class="hm-opt-icon" />
                      <span class="hm-opt-body">
                        <span class="hm-opt-label">
                          {option.label}
                          {recommended ? <span class="hm-opt-badge">Recommended</span> : null}
                        </span>
                        {option.detail ? <span class="hm-opt-detail">{option.detail}</span> : null}
                      </span>
                      {busy ? <Spinner size="small" /> : null}
                    </button>
                  );
                })}
              </div>
            </article>
          );
        })}
      </div>
    </section>
  );
}

// MARK: - Goals & Milestones + Telemetry KPIs

function TelemetryStrip(props: { snapshot: GoalTelemetrySnapshot }): JSX.Element {
  return (
    <div class="hm-kpi-strip" aria-label="Telemetry KPIs">
      {props.snapshot.samples.map((sample) => {
        const delta = formatDeltaPercent(sample.deltaPercent);
        return (
          <span key={sample.collectorID} class={`hm-kpi-chip${sample.regressed ? " regressed" : ""}`} title={sample.reason ?? undefined}>
            <span class="hm-kpi-name">{sample.label}</span>
            <strong class="hm-kpi-val">{formatTelemetryValue(sample)}</strong>
            {delta ? <span class="hm-kpi-delta">{delta}</span> : null}
            {sample.regressed ? <Icon name="exclamationmark.triangle" size={12} /> : null}
          </span>
        );
      })}
    </div>
  );
}

function MilestoneRow(props: { milestone: GoalMilestone }): JSX.Element {
  const { milestone } = props;
  const tone = goalStatusTone(milestone.status);
  return (
    <div class="hm-milestone-row">
      <span class={`hm-ms-dot ${tone}`} aria-hidden="true" />
      <div class="hm-ms-body">
        <div class="hm-ms-head">
          <span class="hm-ms-title">{milestone.title}</span>
          <span class={`hm-status-chip ${tone}`}>{formatAutonomyStatus(milestone.status)}</span>
        </div>
        {milestone.waitingReason ? <div class="hm-ms-sub">{milestone.waitingReason}</div> : null}
        {milestone.lastErrorSummary ? <div class="hm-ms-err">{milestone.lastErrorSummary}</div> : null}
        {milestone.requiredLeases.length ? (
          <div class="hm-ms-sub">Leases: {milestone.requiredLeases.join(", ")}</div>
        ) : null}
      </div>
    </div>
  );
}

export function GoalsSection(): JSX.Element | null {
  const goals = remote.homeGoals.value;
  const error = remote.homeGoalsError.value;
  const [expanded, setExpanded] = useState<ReadonlySet<string>>(new Set());
  if (!remote.homeGoalsSupported.value || (!goals.length && !error)) return null;

  const collapsed = tasksNav.sectionCollapsed("goals");
  const active = activeGoalsCount(goals);

  const toggleGoal = (id: string) => {
    setExpanded((prev) => {
      const next = new Set(prev);
      if (next.has(id)) next.delete(id); else next.add(id);
      return next;
    });
  };

  async function confirmCancel(goal: CantripGoal): Promise<void> {
    const ok = await confirmDialog({
      title: "Cancel goal?",
      confirm: "Cancel Goal",
      destructive: true,
      message: `Cancelling “${goal.title}” releases its active resource leases and stops remaining milestones.`,
    });
    if (!ok) return;
    try { await remote.cancelGoal(goal.id); } catch (failure) { toast(`Cancel failed: ${(failure as Error).message}`); }
  }

  return (
    <section class="hm-autonomy-section" aria-label="Goals">
      <SectionHeading id="hm-goals-heading" title="Goals" count={active || goals.length} noun={["goal", "goals"]}
        collapsed={collapsed} controls="hm-goals-body" onToggle={() => tasksNav.toggleSection("goals")} alwaysCount />
      <div id="hm-goals-body" class="hm-section-body" hidden={collapsed}>
        {collapsed ? null : (
          <>
            <ErrorLine text={error} class="hm-error-banner" />
            <div class="hm-autonomy-list">
              {goals.map((goal) => {
                const isOpen = expanded.has(goal.id);
                const busy = remote.homeGoalChangingID.value === goal.id;
                const tone = goalStatusTone(goal.status);
                const pct = Math.round(goalProgressFraction(goal) * 100);
                const snapshot = latestGoalTelemetry(goal);
                return (
                  <article key={goal.id} class="hm-goal-card">
                    <button type="button" class="hm-goal-toggle" aria-expanded={isOpen} onClick={() => toggleGoal(goal.id)}>
                      <Icon name={isOpen ? "chevron.down" : "chevron.right"} size={12} class="hm-goal-chevron" />
                      <div class="hm-goal-head-text">
                        <div class="hm-goal-title">{goal.title}</div>
                        {goal.summary ? <div class="hm-goal-summary">{goal.summary}</div> : null}
                      </div>
                      <div class="hm-goal-right">
                        <span class={`hm-status-chip ${tone}`}>{formatAutonomyStatus(goal.status)}</span>
                        <span class="hm-goal-count">{goal.passedCount}/{goal.totalMilestones}</span>
                      </div>
                    </button>

                    <div
                      class="hm-progress-track"
                      role="progressbar"
                      aria-label={`${goal.title} progress`}
                      aria-valuenow={pct}
                      aria-valuemin={0}
                      aria-valuemax={100}
                      aria-valuetext={`${goal.passedCount} of ${goal.totalMilestones} milestones passed`}
                    >
                      <div class={`hm-progress-fill ${tone}`} style={{ width: `${pct}%` }} />
                    </div>

                    {snapshot && snapshot.samples.length ? <TelemetryStrip snapshot={snapshot} /> : null}

                    {goal.tripDetail && (goal.status === "blocked" || goal.status === "paused") ? (
                      <div class="hm-risk-banner amber">
                        <Icon name="exclamationmark.triangle" size={14} />
                        <span>{goal.tripDetail}</span>
                      </div>
                    ) : null}

                    {isOpen ? (
                      <div class="hm-goal-details">
                        {goal.milestones.map((ms) => <MilestoneRow key={ms.id} milestone={ms} />)}
                        {goal.telemetryCollectors?.length ? (
                          <div class="hm-goal-kpi-bar">
                            <span class="caption muted">KPI guards: {goal.telemetryCollectors.map((c) => c.label).join(", ")}</span>
                            <button type="button" class="btn small" disabled={busy}
                              onClick={() => void remote.captureGoalTelemetry(goal.id).catch((e) => toast(`Check KPIs failed: ${(e as Error).message}`))}>
                              <Icon name="waveformPath" size={12} />Check KPIs
                            </button>
                          </div>
                        ) : null}
                        <div class="caption muted">
                          Budget: {goal.iterations}/{goal.budget.maxIterations} runs · {goal.budget.maxWallMinutes}m max · {goal.budget.maxConsecutiveSameError}× same-error limit
                        </div>
                      </div>
                    ) : null}

                    {!isGoalTerminal(goal) ? (
                      <div class="hm-goal-actions">
                        {canPauseGoal(goal) ? (
                          <button type="button" class="btn small" disabled={busy}
                            onClick={() => void remote.pauseGoal(goal.id).catch((e) => toast(`Pause failed: ${(e as Error).message}`))}>
                            <Icon name="pause" size={12} />Pause
                          </button>
                        ) : null}
                        {canResumeGoal(goal) ? (
                          <button type="button" class="btn small primary" disabled={busy}
                            onClick={() => void remote.resumeGoal(goal.id).catch((e) => toast(`Resume failed: ${(e as Error).message}`))}>
                            <Icon name="play" size={12} />Resume
                          </button>
                        ) : null}
                        <span class="grow" />
                        <button type="button" class="btn small destructive" disabled={busy} onClick={() => void confirmCancel(goal)}>
                          Cancel
                        </button>
                      </div>
                    ) : null}
                  </article>
                );
              })}
            </div>
          </>
        )}
      </div>
    </section>
  );
}

// MARK: - Resource Leases & Host Memory Admission

export function LeasesSection(): JSX.Element | null {
  const leases = remote.homeLeases.value;
  const memory = remote.homeLeaseMemory.value;
  const hardwareGates = remote.homeHardwareGates.value;
  const error = remote.homeLeasesError.value;
  if (!remote.homeLeasesSupported.value || (!leases.length && !memory && !hardwareGates.length && !error)) return null;
  const collapsed = tasksNav.sectionCollapsed("leases");
  const nowMs = now.value;

  async function confirmRelease(lease: ResourceLease): Promise<void> {
    const ok = await confirmDialog({
      title: `Release ${lease.resource}?`,
      confirm: "Release Lease",
      destructive: true,
      message: `Releases ${lease.resource} held by ${lease.ownerLabel}. Another waiting run may acquire it immediately.`,
    });
    if (!ok) return;
    try { await remote.releaseLease(lease.id); } catch (failure) { toast(`Release failed: ${(failure as Error).message}`); }
  }

  return (
    <section class="hm-autonomy-section" aria-label="Resource Leases">
      <SectionHeading id="hm-leases-heading" title="Resource Leases" count={leases.length} noun={["lease", "leases"]}
        collapsed={collapsed} controls="hm-leases-body" onToggle={() => tasksNav.toggleSection("leases")} alwaysCount />
      <div id="hm-leases-body" class="hm-section-body" hidden={collapsed}>
        {collapsed ? null : (
          <>
            <ErrorLine text={error} class="hm-error-banner" />
            {memory ? (
              <div class="hm-memory-bar">
                <Icon name="gauge.with.dots.needle.33percent" size={14} class={memory.admitsBuildSlot ? "green" : "orange"} />
                <span>
                  Memory pressure: <strong>{memory.pressureLevel}</strong> · {memory.availableGB.toFixed(1)} GB available (min {memory.minFreeGB.toFixed(1)} GB)
                </span>
                <span class="grow" />
                <span class={`hm-status-chip ${memory.admitsBuildSlot ? "green" : "amber"}`}>
                  {memory.admitsBuildSlot ? "Build slot open" : "Build slot gated"}
                </span>
              </div>
            ) : null}
            {leases.length ? (
              <ul class="hm-lease-list">
                {leases.map((lease) => {
                  const busy = remote.homeLeaseReleasingID.value === lease.id;
                  return (
                    <li key={lease.id} class="hm-lease-row">
                      <div class="hm-lease-text">
                        <div class="hm-lease-name">
                          <strong>{lease.resource}</strong>
                          <span class="hm-lease-ttl">{leaseRemainingLabel(lease, nowMs)}</span>
                        </div>
                        <div class="caption muted">{lease.ownerLabel}{lease.ownerPID ? ` · PID ${lease.ownerPID}` : ""}</div>
                      </div>
                      <button type="button" class="btn small destructive" disabled={busy} onClick={() => void confirmRelease(lease)}>
                        {busy ? <Spinner size="small" /> : "Release"}
                      </button>
                    </li>
                  );
                })}
              </ul>
            ) : (
              <div class="caption muted hm-lease-empty">No active resource leases.</div>
            )}
            {hardwareGates.length > 0 ? (
              <ul class="hm-lease-list" style="margin-top:8px">
                {hardwareGates.map((gate) => (
                  <li key={gate.resource} class="hm-lease-row">
                    <div class="hm-lease-info">
                      <div class="hm-lease-top">
                        <strong>{gate.resource}</strong>
                        <span class={`pill ${gate.admits ? "accent" : gate.dominantStatus === "Status unavailable" ? "warning" : "danger"}`}>
                          {gate.dominantStatus}
                        </span>
                      </div>
                      {gate.checks.length > 0 ? (
                        <details class="caption muted">
                          <summary>{gate.checks.length} hardware check{gate.checks.length === 1 ? "" : "s"}</summary>
                          {gate.checks.map((c) => (
                            <div key={c.id}>{c.state === "pass" ? "✓" : c.state === "unavailable" ? "?" : "⚠"} {c.label}: {c.detail}</div>
                          ))}
                        </details>
                      ) : null}
                    </div>
                  </li>
                ))}
              </ul>
            ) : null}
          </>
        )}
      </div>
    </section>
  );
}

// MARK: - Event & Threshold Triggers

export function TriggersSection(): JSX.Element | null {
  const items = triggersListSignal.value;
  const errorText = triggersErrorSignal.value;
  const [busyID, setBusyID] = useState<string | null>(null);
  const connected = remote.isConnected.value;

  const reload = async () => {
    try {
      const resp = await api<{ triggers: EventTriggerItem[] }>("/api/v1/home/triggers");
      if (Array.isArray(resp.triggers)) triggersListSignal.value = resp.triggers;
      triggersErrorSignal.value = null;
    } catch (err) {
      const status = (err as { status?: number })?.status;
      if (status !== 404 && status !== 405) {
        triggersErrorSignal.value = `Could not load triggers: ${(err as Error).message}`;
      }
    }
  };

  useEffect(() => {
    if (connected) void reload();
  }, [connected]);

  if (!items.length && !errorText) return null;

  const toggle = async (trig: EventTriggerItem) => {
    setBusyID(trig.id);
    try {
      await api(`/api/v1/home/triggers/${pathComponent(trig.id)}/toggle`, { method: "POST", body: { enabled: !trig.enabled } });
      await reload();
    } catch (err) {
      toast(`Could not update trigger: ${(err as Error).message}`);
    } finally {
      setBusyID(null);
    }
  };

  const testFire = async (trig: EventTriggerItem) => {
    setBusyID(trig.id);
    try {
      await api(`/api/v1/home/triggers/${pathComponent(trig.id)}/test`, { method: "POST", body: {} });
      toast(`Test-fired “${trig.name}”`);
      await reload();
    } catch (err) {
      toast(`Could not test trigger: ${(err as Error).message}`);
    } finally {
      setBusyID(null);
    }
  };

  const remove = async (trig: EventTriggerItem) => {
    const ok = await confirmDialog({
      title: `Remove trigger “${trig.name}”?`,
      message: trig.conditionSummary,
      confirm: "Remove",
      destructive: true,
    });
    if (!ok) return;
    setBusyID(trig.id);
    try {
      await api(`/api/v1/home/triggers/${pathComponent(trig.id)}`, { method: "DELETE" });
      await reload();
    } catch (err) {
      toast(`Could not remove trigger: ${(err as Error).message}`);
    } finally {
      setBusyID(null);
    }
  };

  return (
    <section class="hm-autonomy-section" aria-label="Event Triggers">
      <div class="hm-autonomy-head">
        <span class="hm-autonomy-title">Event Triggers</span>
        <span class="hm-autonomy-pill neutral">{items.length}</span>
      </div>
      <ErrorLine text={errorText} class="hm-error-banner" />
      <ul class="hm-lease-list">
        {items.map((trig) => {
          const busy = busyID === trig.id;
          const lastFired = trig.lastFiredAt ? ` · last fired ${new Date(trig.lastFiredAt * 1000).toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" })}` : "";
          return (
            <li key={trig.id} class="hm-lease-row">
              <div class="hm-lease-info">
                <div class="hm-lease-top">
                  <span class="pill neutral">{trig.kindLabel}</span>
                  <strong>{trig.name}</strong>
                  <span class={`pill ${trig.enabled ? "accent" : "warning"}`}>{trig.enabled ? "Armed" : "Paused"}</span>
                </div>
                <div class="caption muted">
                  {trig.conditionSummary} · cooldown {trig.cooldownSeconds}s{trig.fireCount ? ` · fired ${trig.fireCount}×` : ""}{lastFired}
                </div>
              </div>
              <div class="row" style="gap:6px">
                <button type="button" class="btn small" disabled={busy} onClick={() => void toggle(trig)}>
                  {trig.enabled ? "Pause" : "Resume"}
                </button>
                <button type="button" class="btn small" disabled={busy} onClick={() => void testFire(trig)}>Test</button>
                <button type="button" class="btn small destructive" disabled={busy} onClick={() => void remove(trig)}>Remove</button>
              </div>
            </li>
          );
        })}
      </ul>
    </section>
  );
}
