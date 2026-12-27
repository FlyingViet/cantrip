// Collapsible 3rd-column Right Inspector (matching CantripHomeInspector.swift & CantripAgentInspectorView.swift).
// Switches automatically between Home/Tab Inspector (Activity | Live | Terminal) and Agent Inspector (Activity | Profile | Spaces | Comms).
import type { JSX } from "preact";
import { useEffect, useRef } from "preact/hooks";
import type { ProactiveSuggestion, ResolvedAgentRule, SpecialistAgent } from "../../api/agentsAndSpaces";
import type { WaitingPrompt } from "../../api/types";
import { bridge } from "../../bridge";
import {
  acceptSuggestion,
  agentDetails,
  agents,
  dismissSuggestion,
  homeSpaces,
  homeSuggestions,
  loadAgentDetail,
  patchAgent,
  pinnedSpaces,
  runScoutNow,
  sharedRules,
  snoozeSuggestion,
  spacesSupported,
  suggestionsScoutRunning,
  suggestionsSupported,
} from "../../state/agentsAndSpaces";
import { approvalFocus, openApprovals, openPrompts, shownApprovals } from "../../state/approvals";
import * as nav from "../../state/nav";
import * as remote from "../../state/remote";
import { DecisionsSection, GoalsSection, hasAutonomyContent, LeasesSection, TriggersSection } from "../home/AutonomyViews";
import { Icon, symbolIcon } from "../icons";
import { toast } from "../kit";
import { isSafeSpaceLink, sanitizeAccentHex } from "../spaces/spaceKit";
import { ActionBrokerCard } from "../transcript/ActionBrokerCard";
import { ChildResultCard } from "../transcript/ChildTabs";
import { InputCard, SecureInputButton } from "../transcript/Inputs";
import { HandoffResultCard } from "../transcript/Message";
import { MuseRequestCard } from "../transcript/MuseRequest";
import { TerminalPane } from "../transcript/TerminalPane";
import { ActivityInspectorSegment } from "../activity/TurnActivity";

export function inspectorAttentionCount(): number {
  // A tab whose questions are listed is counted by the list; a private tab only has its count.
  const asking = listedInputs(), home = remote.homeSummary.value;
  const listed = home ? [...remote.sessions.value, home] : remote.sessions.value;
  const inputs = listed.reduce((acc, s) => acc + (asking.includes(s.id) ? 0 : Math.max(0, s.pendingInputCount ?? 0)), 0);
  const hidden = asking.filter((id) => !listed.some((s) => s.id === id)).length;
  const bgInputs = Math.max(0, Math.max(0, home?.backgroundInputCount ?? 0) - hidden);
  return inputs + bgInputs + remote.pendingDecisionsCount.value + openApprovals.value.length + openPrompts.value.length;
}

/** The tabs whose questions and permission asks Live lists, once per ask. */
function listedInputs(): string[] {
  return openPrompts.value.filter((prompt) => prompt.type === "input").map((prompt) => prompt.sessionID);
}

export function InspectorPane(): JSX.Element {
  const openAgent = nav.openAgentID.value
    ? agents.value.find((a) => a.id === nav.openAgentID.value) ?? null
    : null;

  if (openAgent) {
    return <AgentInspector agent={openAgent} />;
  }
  return <HomeInspector />;
}

// MARK: - Home / Tab Live Inspector (Activity | Live | Terminal)

function HomeInspector(): JSX.Element {
  const seg = nav.inspectorSegment.value;
  const terminalBusy = Boolean(remote.selectedSession.value?.terminalBusy);
  const streaming = Boolean(remote.selectedSession.value?.isStreaming);

  const tabs = ["activity", "live", "terminal"] as const;

  return (
    <aside class="inspector" aria-label="Inspector" data-id="home.inspector">
      <div class="inspector-header">
        <div class="inspector-seg" role="tablist" aria-label="Inspector mode">
          {tabs.map((item, idx) => {
            const active = seg === item;
            const label = item === "activity" ? "Activity" : item === "live" ? "Live" : "Terminal";
            return (
              <button
                key={item}
                id={`home-inspector-tab-${item}`}
                type="button"
                role="tab"
                aria-selected={active}
                aria-controls="home-inspector-panel"
                tabIndex={active ? 0 : -1}
                class={`inspector-seg-btn${active ? " active" : ""}`}
                data-id={`inspector.segment.${item}`}
                onClick={() => { nav.inspectorSegment.value = item; }}
                onKeyDown={(e) => {
                  const next = e.key === "ArrowRight" ? tabs[(idx + 1) % tabs.length]
                    : e.key === "ArrowLeft" ? tabs[(idx - 1 + tabs.length) % tabs.length]
                    : e.key === "Home" ? tabs[0]
                    : e.key === "End" ? tabs[tabs.length - 1]
                    : null;
                  if (next) {
                    e.preventDefault();
                    nav.inspectorSegment.value = next;
                    document.getElementById(`home-inspector-tab-${next}`)?.focus();
                  }
                }}
              >
                {item === "activity" && streaming ? <span class="inspector-dot amber" aria-hidden="true" /> : null}
                <span>{label}</span>
                {item === "terminal" && terminalBusy ? <span class="inspector-dot amber" aria-hidden="true" /> : null}
              </button>
            );
          })}
        </div>
        <button type="button" class="icon-btn inspector-close-btn" aria-label="Close Inspector" title="Close Inspector"
          onClick={() => { nav.inspectorOpen.value = false; }}>
          <Icon name="xmark" size={14} />
        </button>
      </div>

      <div id="home-inspector-panel" role="tabpanel" aria-labelledby={`home-inspector-tab-${seg}`} class="inspector-body">
        {seg === "activity" ? <ActivityInspectorSegment /> : seg === "live" ? <LiveSegment /> : <InspectorTerminalSegment />}
      </div>
    </aside>
  );
}

/** A waiting prompt with the card its chat draws, so an answer here takes the same way as one there. */
export function WaitingPromptCard(props: { prompt: WaitingPrompt }): JSX.Element {
  const { prompt } = props;
  switch (prompt.type) {
    case "input":
      return prompt.input.kind === "secret" ? <SecureInputButton sessionID={prompt.sessionID} />
        : <InputCard request={prompt.input} sessionID={prompt.sessionID} busy={remote.isMutating.value} />;
    case "child": return <ChildResultCard parentID={prompt.sessionID} child={prompt.child} />;
    case "muse": return <MuseRequestCard card={prompt.muse} />;
    case "handoff": return <HandoffResultCard result={prompt.handoff} />;
  }
}

function WaitingPromptRow(props: { prompt: WaitingPrompt }): JSX.Element {
  return (
    <div class="insp-approval" data-prompt={props.prompt.id}>
      {props.prompt.originTitle ? <div class="insp-row-sub">From {props.prompt.originTitle}</div> : null}
      {/* Its card alone may not say enough to answer: the chat is one press away. */}
      {remote.sessions.value.some((s) => s.id === props.prompt.sessionID) ? (
        <button type="button" class="btn plain small" aria-label={`Open ${props.prompt.originTitle || "its tab"}`} onClick={() => nav.openTab(props.prompt.sessionID)}>Open tab</button>
      ) : null}
      <WaitingPromptCard prompt={props.prompt} />
    </div>
  );
}

/** Everything waiting for the user on the Mac, first in Live: the same cards and buttons as in the transcript. */
export function ApprovalsSection(props: { saysWhenEmpty?: boolean }): JSX.Element | null {
  const cards = shownApprovals.value, prompts = openPrompts.value, open = openApprovals.value.length + prompts.length, focus = approvalFocus.value;
  const section = useRef<HTMLElement>(null);
  const ready = cards.some((card) => card.id === focus);
  useEffect(() => {
    if (!focus || !ready) return;
    const card = section.current?.querySelector<HTMLElement>(`[data-approval="${CSS.escape(focus)}"]`);
    card?.scrollIntoView({ block: "nearest" });
    card?.focus({ preventScroll: true });
  }, [focus, ready]);
  if (cards.length + prompts.length === 0) return props.saysWhenEmpty ? <div class="insp-empty">Nothing is waiting for you.</div> : null;
  return (
    <section class="insp-section" ref={section} aria-label="Waiting for you" data-id="inspector.approvals">
      <div class="insp-section-head">
        <span>Waiting for you</span>
        {open > 0 ? <span class="insp-pill working">{open}</span> : null}
      </div>
      {/* What stops work comes first. */}
      {prompts.filter((prompt) => prompt.type === "input").map((prompt) => <WaitingPromptRow key={prompt.id} prompt={prompt} />)}
      {cards.map((card) => (
        <div key={card.id} class="insp-approval" data-approval={card.id} tabIndex={-1}>
          {card.originTitle ? <div class="insp-row-sub">From {card.originTitle}</div> : null}
          <ActionBrokerCard card={card} />
        </div>
      ))}
      {prompts.filter((prompt) => prompt.type !== "input").map((prompt) => <WaitingPromptRow key={prompt.id} prompt={prompt} />)}
    </section>
  );
}

function LiveSegment(): JSX.Element {
  const streamingTabs = remote.sessions.value.filter((s) => s.isStreaming);
  const homeStreaming = Boolean(remote.homeSummary.value?.isStreaming);
  const bgRuns = (remote.homeBackground.value?.runs ?? []).filter((r) => r.status === "running");
  // What is listed above with its own card needs no row that only opens its tab. Private tabs and older Macs keep the row.
  const asking = listedInputs();
  const attentionTabs = remote.sessions.value.filter((s) => (s.pendingInputCount ?? 0) > 0 && !asking.includes(s.id));
  const pinned = pinnedSpaces.value;
  const suggestions = homeSuggestions.value;
  const upcoming = (remote.homeUpcoming.value ?? []).slice(0, 4);

  async function onAcceptSuggestion(s: ProactiveSuggestion): Promise<void> {
    try {
      const res = await acceptSuggestion(s.id);
      if (res.result === "open" && res.url && isSafeSpaceLink(res.url)) bridge.openExternal?.(res.url);
      else if (res.result === "space" && res.spaceID) nav.openSpace(res.spaceID);
      else if (s.action.prompt) nav.openChat(s.action.prompt);
      if (res.message) toast(res.message);
    } catch (e) {
      toast(`Couldn't apply suggestion: ${(e as Error).message}`);
    }
  }

  return (
    <div class="inspector-scroll">
      <ApprovalsSection />
      <section class="insp-section">
        <div class="insp-section-head">
          <span>Running</span>
          {(streamingTabs.length + bgRuns.length + (homeStreaming ? 1 : 0)) > 0 ? (
            <span class="insp-pill working">{streamingTabs.length + bgRuns.length + (homeStreaming ? 1 : 0)} active</span>
          ) : null}
        </div>
        {!homeStreaming && streamingTabs.length === 0 && bgRuns.length === 0 ? (
          <div class="insp-empty">All quiet — nothing streaming right now.</div>
        ) : (
          <div class="insp-list">
            {homeStreaming ? (
              <button type="button" class="insp-row" onClick={() => nav.showHome("chat")}>
                <span class="inspector-dot blue pulse" />
                <div class="insp-row-text">
                  <div class="insp-row-title">Cantrip Home</div>
                  <div class="insp-row-sub">{remote.homeSummary.value?.status || "Working…"}</div>
                </div>
              </button>
            ) : null}
            {streamingTabs.map((t) => (
              <button key={t.id} type="button" class="insp-row" onClick={() => nav.openTab(t.id)}>
                <span class="inspector-dot blue pulse" />
                <div class="insp-row-text">
                  <div class="insp-row-title">{remote.tabTitle(t)}</div>
                  <div class="insp-row-sub">{t.status || "Working…"}</div>
                </div>
              </button>
            ))}
            {bgRuns.map((r) => (
              <button key={r.id} type="button" class="insp-row" onClick={() => nav.showBackground(r.sessionID ?? r.id)}>
                <span class="inspector-dot amber pulse" />
                <div class="insp-row-text">
                  <div class="insp-row-title">{r.label}</div>
                  <div class="insp-row-sub">{r.summary || "Background run"}</div>
                </div>
              </button>
            ))}
          </div>
        )}
      </section>

      {(attentionTabs.length > 0 || remote.errorMessage.value) ? (
        <section class="insp-section">
          <div class="insp-section-head"><span>Needs Attention</span></div>
          <div class="insp-list">
            {remote.errorMessage.value ? (
              <div class="insp-alert">{remote.errorMessage.value}</div>
            ) : null}
            {attentionTabs.map((t) => (
              <button key={t.id} type="button" class="insp-row attention" onClick={() => nav.openTab(t.id)}>
                <span class="inspector-dot amber" />
                <div class="insp-row-text">
                  <div class="insp-row-title">{remote.tabTitle(t)}</div>
                  <div class="insp-row-sub">{t.pendingInputCount} approval{(t.pendingInputCount ?? 0) === 1 ? "" : "s"} waiting</div>
                </div>
              </button>
            ))}
          </div>
        </section>
      ) : null}

      {hasAutonomyContent() ? (
        <section class="insp-section insp-autonomy">
          <DecisionsSection />
          <GoalsSection />
          <LeasesSection />
          <TriggersSection />
        </section>
      ) : null}

      {suggestionsSupported.value ? (
        <section class="insp-section">
          <div class="insp-section-head">
            <span>For You</span>
            <button type="button" class="insp-link-btn" disabled={suggestionsScoutRunning.value} onClick={() => void runScoutNow()}>
              <Icon name="sparkles" size={12} />
              <span>{suggestionsScoutRunning.value ? "Scouting…" : "Scout"}</span>
            </button>
          </div>
          {suggestions.length === 0 ? (
            <div class="insp-empty">No proactive suggestions right now.</div>
          ) : (
            <div class="insp-list">
              {suggestions.map((s) => (
                <div key={s.id} class={`insp-suggestion${s.urgency === "high" ? " high" : ""}`}>
                  <div class="insp-sugg-head">
                    <Icon name={s.category === "finance" ? "dollarsign.circle" : s.category === "travel" ? "airplane" : s.category === "schedule" ? "calendar" : "lightbulb"} size={14} />
                    <strong>{s.title}</strong>
                  </div>
                  {s.summary ? <p class="insp-sugg-body">{s.summary}</p> : null}
                  {s.whyNow ? <div class="insp-sugg-why">{s.whyNow}</div> : null}
                  <div class="insp-sugg-actions">
                    <button type="button" class="btn small primary" onClick={() => void onAcceptSuggestion(s)}>{s.action.label || "Open"}</button>
                    <button type="button" class="btn small" onClick={() => void snoozeSuggestion(s.id, 4)}>Snooze</button>
                    <button type="button" class="btn small" onClick={() => void dismissSuggestion(s.id, false)} aria-label="Dismiss suggestion">
                      <Icon name="xmark" size={12} />
                    </button>
                  </div>
                </div>
              ))}
            </div>
          )}
        </section>
      ) : null}

      {spacesSupported.value ? (
        <section class="insp-section">
          <div class="insp-section-head">
            <span>Pinned Spaces</span>
            <button type="button" class="insp-link-btn" onClick={() => nav.showHome("spaces")}>
              All ({homeSpaces.value.length})
            </button>
          </div>
          {pinned.length === 0 ? (
            <div class="insp-empty">Pin any interactive Space to launch it from here, or ask Home to build one.</div>
          ) : (
            <div class="insp-space-grid">
              {pinned.slice(0, 6).map((sp) => {
                const accent = sanitizeAccentHex(sp.accent);
                return (
                  <button key={sp.id} type="button" class="insp-space-card" onClick={() => nav.openSpace(sp.id)}>
                    <span class="space-badge small" style={{ background: `${accent}24`, color: accent }}>
                      <Icon name={symbolIcon(sp.icon) ?? "sparkles"} size={14} />
                    </span>
                    <span class="insp-space-name">{sp.name}</span>
                  </button>
                );
              })}
            </div>
          )}
        </section>
      ) : null}

      {upcoming.length > 0 ? (
        <section class="insp-section">
          <div class="insp-section-head">
            <span>Upcoming</span>
            <button type="button" class="insp-link-btn" onClick={() => nav.showHome("tasks")}>Tasks</button>
          </div>
          <div class="insp-list">
            {upcoming.map((item) => (
              <button key={item.id} type="button" class="insp-row" onClick={() => nav.showHome("tasks")}>
                <Icon name="clock" size={14} class="muted" />
                <div class="insp-row-text">
                  <div class="insp-row-title">{item.title}</div>
                  <div class="insp-row-sub">{item.schedule}</div>
                </div>
              </button>
            ))}
          </div>
        </section>
      ) : null}
    </div>
  );
}

function InspectorTerminalSegment(): JSX.Element {
  const session = remote.selectedSession.value;
  if (!session) return <div class="insp-empty padded">Open a chat or project tab to use its terminal.</div>;
  if (session.supportsTerminal === false) return <div class="insp-empty padded">This host doesn't expose a remote terminal for this session.</div>;
  return (
    <div class="insp-terminal-wrap">
      <TerminalPane session={session} embedded onClose={() => { nav.inspectorSegment.value = "live"; }} />
    </div>
  );
}

// MARK: - Specialist Agent Inspector (Activity | Profile | Spaces | Comms)

function AgentInspector(props: { agent: SpecialistAgent }): JSX.Element {
  const { agent } = props;
  // Approvals wait here too, from every tab; without any there is no Live pane to pick.
  const hasLive = shownApprovals.value.length > 0 || openPrompts.value.length > 0 || nav.agentInspectorSegment.value === "live";
  const seg = nav.agentInspectorSegment.value;
  const detail = agentDetails.value.get(agent.id);
  const accent = sanitizeAccentHex(agent.accent);

  useEffect(() => { void loadAgentDetail(agent.id); }, [agent.id]);

  const resolvedRules: ResolvedAgentRule[] = detail?.resolvedRules ?? agent.resolvedRules ?? [];
  const ownedSpaces = detail?.spaces ?? homeSpaces.value.filter((s) => agent.ownedSpaceIDs.includes(s.id));
  const comms = detail?.comms ?? [];

  async function toggleRule(rule: ResolvedAgentRule): Promise<void> {
    try {
      if (rule.source === "shared" && rule.sharedRuleID) {
        const nextLinks = agent.sharedRuleLinks.map((l) =>
          l.ruleID === rule.sharedRuleID ? { ...l, paused: !l.paused } : l,
        );
        await patchAgent(agent.id, { sharedRuleLinks: nextLinks });
      } else {
        const nextCustom = agent.customRules.map((c) =>
          c.id === rule.id ? { ...c, enabled: !c.enabled } : c,
        );
        await patchAgent(agent.id, { customRules: nextCustom });
      }
    } catch (e) {
      toast(`Couldn't toggle rule: ${(e as Error).message}`);
    }
  }

  const streaming = Boolean(remote.selectedSession.value?.isStreaming);

  const agentTabs: nav.AgentInspectorSegment[] = ["activity", "profile", "spaces", "comms", ...(hasLive ? ["live" as const] : [])];

  return (
    <aside class="inspector" aria-label={`${agent.name} Inspector`} data-id="agent.inspector.root">
      <div class="inspector-header">
        <div class="inspector-seg" role="tablist" aria-label="Agent inspector">
          {agentTabs.map((item, idx) => {
            const active = seg === item;
            const label = item === "live" ? "Live" : item === "activity" ? "Activity" : item === "profile" ? "Profile" : item === "spaces" ? "Spaces" : "Comms";
            return (
              <button
                key={item}
                id={`agent-inspector-tab-${item}`}
                type="button"
                role="tab"
                aria-selected={active}
                aria-controls="agent-inspector-panel"
                tabIndex={active ? 0 : -1}
                class={`inspector-seg-btn${active ? " active" : ""}`}
                data-id={`agent.inspector.tab.${item}`}
                onClick={() => { nav.agentInspectorSegment.value = item; }}
                onKeyDown={(e) => {
                  const next = e.key === "ArrowRight" ? agentTabs[(idx + 1) % agentTabs.length]
                    : e.key === "ArrowLeft" ? agentTabs[(idx - 1 + agentTabs.length) % agentTabs.length]
                    : e.key === "Home" ? agentTabs[0]
                    : e.key === "End" ? agentTabs[agentTabs.length - 1]
                    : null;
                  if (next) {
                    e.preventDefault();
                    nav.agentInspectorSegment.value = next;
                    document.getElementById(`agent-inspector-tab-${next}`)?.focus();
                  }
                }}
              >
                {item === "activity" && streaming ? <span class="inspector-dot amber" aria-hidden="true" /> : null}
                <span>{label}</span>
              </button>
            );
          })}
        </div>
        <button type="button" class="icon-btn inspector-close-btn" aria-label="Close Inspector" title="Close Inspector"
          onClick={() => { nav.inspectorOpen.value = false; }}>
          <Icon name="xmark" size={14} />
        </button>
      </div>

      {seg === "activity" ? (
        <div id="agent-inspector-panel" role="tabpanel" aria-labelledby="agent-inspector-tab-activity" class="inspector-body"><ActivityInspectorSegment /></div>
      ) : (
      <div id="agent-inspector-panel" role="tabpanel" aria-labelledby={`agent-inspector-tab-${seg}`} class="inspector-scroll">
        {seg === "live" ? <ApprovalsSection saysWhenEmpty /> : seg === "profile" ? (
          <>
            <div class="insp-agent-card">
              <div class="insp-agent-head">
                <span class="agent-badge" style={{ background: `${accent}24`, color: accent }}>
                  <Icon name={symbolIcon(agent.icon) ?? "sparkles"} size={18} />
                </span>
                <div class="insp-agent-titles">
                  <strong>{agent.name}</strong>
                  {agent.subtitle ? <span class="muted">{agent.subtitle}</span> : null}
                </div>
              </div>
              {agent.expertise ? <p class="insp-agent-bio">{agent.expertise}</p> : null}
              <div class="insp-agent-badges">
                <span class="insp-pill">{agent.modelTier || "standard"}</span>
                <span class={`insp-pill${agent.privacyMode === "localOnly" ? " working" : ""}`}>
                  {agent.privacyMode === "localOnly" ? "Local-only" : "Cloud allowed"}
                </span>
                <span class={`insp-pill${agent.canAccessCodingProjects ? "" : " muted"}`}>
                  {agent.canAccessCodingProjects ? "Coding access" : "No coding repos"}
                </span>
              </div>
              <div class="insp-agent-actions">
                <button type="button" class="btn small primary" onClick={() => { nav.sheet.value = { kind: "agentEditor", agentID: agent.id }; }}>
                  <Icon name="pencil" size={12} />
                  <span>Edit Profile</span>
                </button>
                <button type="button" class="btn small" onClick={() => { nav.sheet.value = { kind: "ruleLibrary" }; }}>
                  <Icon name="books.vertical" size={12} />
                  <span>Rules ({sharedRules.value.length})</span>
                </button>
              </div>
            </div>

            <section class="insp-section">
              <div class="insp-section-head">
                <span>Standing Rules ({resolvedRules.filter((r) => r.effectivelyActive).length}/{resolvedRules.length})</span>
              </div>
              {resolvedRules.length === 0 ? (
                <div class="insp-empty">No rules attached yet. Edit Profile to add guidance or guardrails.</div>
              ) : (
                <div class="insp-list">
                  {resolvedRules.map((rule) => (
                    <div key={`${rule.source}:${rule.id}`} class={`insp-rule-row${rule.effectivelyActive ? "" : " paused"}`}>
                      <div class="insp-rule-info">
                        <div class="insp-rule-top">
                          <span class={`insp-pill ${rule.kind === "guardrail" ? "danger" : "accent"}`}>
                            {rule.kind === "guardrail" ? "Guardrail" : "Guidance"}
                          </span>
                          <span class="insp-rule-src">{rule.source === "shared" ? "Shared" : "Custom"}</span>
                        </div>
                        <div class="insp-rule-text">{rule.instruction}</div>
                      </div>
                      <button type="button" class="btn small" onClick={() => void toggleRule(rule)}
                        title={rule.effectivelyActive ? "Pause rule for this agent" : "Resume rule"}>
                        {rule.effectivelyActive ? "On" : "Off"}
                      </button>
                    </div>
                  ))}
                </div>
              )}
            </section>

            <section class="insp-section">
              <div class="insp-section-head"><span>Allowed MCP Tools</span></div>
              {agent.allowedMCPServers.length === 0 ? (
                <div class="insp-empty">None scoped — uses default safe tools only.</div>
              ) : (
                <div class="insp-chip-wrap">
                  {agent.allowedMCPServers.map((s) => <span key={s} class="insp-pill">{s}</span>)}
                </div>
              )}
            </section>
          </>
        ) : seg === "spaces" ? (
          <section class="insp-section">
            <div class="insp-section-head"><span>Owned Spaces ({ownedSpaces.length})</span></div>
            {ownedSpaces.length === 0 ? (
              <div class="insp-empty">No Spaces owned by {agent.name} yet.</div>
            ) : (
              <div class="insp-list">
                {ownedSpaces.map((sp) => (
                  <button key={sp.id} type="button" class="insp-row" onClick={() => nav.openSpace(sp.id)}>
                    <Icon name={symbolIcon(sp.icon) ?? "sparkles"} size={14} />
                    <div class="insp-row-text">
                      <div class="insp-row-title">{sp.name}</div>
                      {sp.subtitle ? <div class="insp-row-sub">{sp.subtitle}</div> : null}
                    </div>
                  </button>
                ))}
              </div>
            )}
          </section>
        ) : (
          <section class="insp-section">
            <div class="insp-section-head"><span>Agent Collaboration Log</span></div>
            {comms.length === 0 ? (
              <div class="insp-empty">No consultations or handoffs recorded for {agent.name} yet.</div>
            ) : (
              <div class="insp-list">
                {comms.map((ev) => (
                  <div key={ev.id} class="insp-comm-card">
                    <div class="insp-comm-head">
                      <span class="insp-pill">{ev.kind}</span>
                      <span class="muted">{ev.fromLabel} → {ev.toLabel}</span>
                    </div>
                    <p class="insp-comm-summary">{ev.summary}</p>
                  </div>
                ))}
              </div>
            )}
          </section>
        )}
      </div>
      )}
    </aside>
  );
}
