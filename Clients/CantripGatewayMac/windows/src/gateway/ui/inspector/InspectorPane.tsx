// Collapsible 3rd-column Right Inspector (matching CantripHomeInspector.swift & CantripAgentInspectorView.swift).
// Switches automatically between Home/Tab Inspector (Live | Spaces | Terminal) and Agent Inspector (Profile | Spaces | Comms).
import type { JSX } from "preact";
import { useEffect, useState } from "preact/hooks";
import type { ProactiveSuggestion, ResolvedAgentRule, SpecialistAgent } from "../../api/agentsAndSpaces";
import { bridge } from "../../bridge";
import {
  acceptSuggestion,
  agentDetails,
  agents,
  dismissSuggestion,
  homeSpaces,
  homeSuggestions,
  loadAgentDetail,
  loadSpaceDetail,
  patchAgent,
  pinnedSpaces,
  refreshSpaces,
  runScoutNow,
  sharedRules,
  snoozeSuggestion,
  spaceDetailErrors,
  spaceDetailLoading,
  spaceDetails,
  spacesError,
  spacesSupported,
  suggestionsScoutRunning,
  suggestionsSupported,
} from "../../state/agentsAndSpaces";
import * as nav from "../../state/nav";
import * as remote from "../../state/remote";
import { DecisionsSection, GoalsSection, hasAutonomyContent, LeasesSection, TriggersSection } from "../home/AutonomyViews";
import { Icon, symbolIcon } from "../icons";
import { toast } from "../kit";
import { isSafeSpaceLink, sanitizeAccentHex } from "../spaces/spaceKit";
import { SpaceFrame } from "../spaces/SpaceView";
import { TerminalPane } from "../transcript/TerminalPane";
import { ActivityInspectorSegment } from "../activity/TurnActivity";
import { extractReasoningTurns, ReasoningInspectorSegment } from "../activity/ReasoningInspector";

export function inspectorAttentionCount(): number {
  const tabInputs = remote.sessions.value.reduce((acc, s) => acc + Math.max(0, s.pendingInputCount ?? 0), 0);
  const homeInputs = Math.max(0, remote.homeSummary.value?.pendingInputCount ?? 0);
  const bgInputs = Math.max(0, remote.homeSummary.value?.backgroundInputCount ?? 0);
  return tabInputs + homeInputs + bgInputs + remote.pendingDecisionsCount.value;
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

// MARK: - Home / Tab Live Inspector (Activity | Live | Spaces | Terminal)

function HomeInspector(): JSX.Element {
  const seg = nav.inspectorSegment.value;
  const terminalBusy = Boolean(remote.selectedSession.value?.terminalBusy);
  const streaming = Boolean(remote.selectedSession.value?.isStreaming);
  const reasoningCount = extractReasoningTurns(remote.selectedSession.value).length;

  const tabs = ["activity", "reasoning", "live", "spaces", "terminal"] as const;

  return (
    <aside class="inspector" aria-label="Inspector" data-id="home.inspector">
      <div class="inspector-header">
        <div class="inspector-seg" role="tablist" aria-label="Inspector mode">
          {tabs.map((item, idx) => {
            const active = seg === item;
            const label = item === "activity" ? "Activity" : item === "reasoning" ? "Reasoning" : item === "live" ? "Live" : item === "spaces" ? "Spaces" : "Terminal";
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
                {(item === "activity" || item === "reasoning") && streaming ? <span class="inspector-dot amber" aria-hidden="true" /> : null}
                <span>{label}</span>
                {item === "reasoning" && reasoningCount > 0 ? <span class="inspector-count">{reasoningCount}</span> : null}
                {item === "terminal" && terminalBusy ? <span class="inspector-dot amber" aria-hidden="true" /> : null}
                {item === "spaces" && homeSpaces.value.length > 0 ? <span class="inspector-count">{homeSpaces.value.length}</span> : null}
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
        {seg === "activity" ? <ActivityInspectorSegment /> : seg === "reasoning" ? <ReasoningInspectorSegment /> : seg === "live" ? <LiveSegment /> : seg === "spaces" ? <SpacesSegment /> : <InspectorTerminalSegment />}
      </div>
    </aside>
  );
}

function LiveSegment(): JSX.Element {
  const streamingTabs = remote.sessions.value.filter((s) => s.isStreaming);
  const homeStreaming = Boolean(remote.homeSummary.value?.isStreaming);
  const bgRuns = (remote.homeBackground.value?.runs ?? []).filter((r) => r.status === "running");
  const attentionTabs = remote.sessions.value.filter((s) => (s.pendingInputCount ?? 0) > 0);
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
            <button type="button" class="insp-link-btn" onClick={() => { nav.inspectorSegment.value = "spaces"; }}>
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

function SpacesSegment(): JSX.Element {
  const [query, setQuery] = useState("");
  const spaces = homeSpaces.value;
  const filtered = query.trim()
    ? spaces.filter((s) => `${s.name} ${s.subtitle ?? ""}`.toLowerCase().includes(query.trim().toLowerCase()))
    : spaces;
  const activeSpace = filtered.find((s) => s.id === nav.inspectorSpaceID.value) ?? filtered[0] ?? null;
  const activeID = activeSpace?.id ?? null;
  const detail = activeID ? spaceDetails.value.get(activeID) : null;
  const loadError = activeID ? spaceDetailErrors.value.get(activeID) ?? null : null;
  const loading = activeID ? spaceDetailLoading.value.has(activeID) : false;

  useEffect(() => {
    if (activeID && !spaceDetails.peek().has(activeID) && !spaceDetailLoading.peek().has(activeID)) {
      void loadSpaceDetail(activeID);
    }
  }, [activeID]);

  return (
    <div class="insp-spaces-wrap">
      <div class="insp-spaces-top">
        <div class="insp-search">
          <Icon name="magnifyingglass" size={14} />
          <input type="search" value={query} placeholder="Filter Spaces…" aria-label="Filter Spaces"
            onInput={(e) => setQuery((e.target as HTMLInputElement).value)} />
        </div>
        <button type="button" class="btn small primary" title="Ask Home to build a new Space" aria-label="New Space"
          onClick={() => nav.openChat("Build an interactive Cantrip Space for ")}>
          <Icon name="plus" size={14} />
        </button>
      </div>

      {filtered.length === 0 ? (
        spaces.length === 0 && spacesError.value ? (
          <div class="insp-space-error" role="alert" data-id="inspector.spaces.error">
            <Icon name="exclamationmark.triangle" size={18} class="orange" />
            <p class="insp-space-error-msg">{spacesError.value}</p>
            <button type="button" class="btn small primary" data-id="inspector.spaces.retry" onClick={() => void refreshSpaces()}>
              <Icon name="arrow.clockwise" size={12} />
              <span>Retry</span>
            </button>
          </div>
        ) : (
          <div class="insp-empty padded">
            {query.trim()
              ? "No Spaces match your filter."
              : spacesSupported.value
                ? "No interactive Spaces yet. Click + to ask Home to build a dashboard, tracker, or tool."
                : "This host doesn't expose Interactive Spaces yet."}
          </div>
        )
      ) : (
        <>
          <div class="insp-space-pills">
            {filtered.map((sp) => {
              const accent = sanitizeAccentHex(sp.accent);
              const selected = sp.id === activeID;
              return (
                <button key={sp.id} type="button" class={`insp-space-pill${selected ? " selected" : ""}`}
                  style={selected ? { borderColor: accent } : undefined}
                  onClick={() => {
                    nav.inspectorSpaceID.value = sp.id;
                    if (sp.id === activeID && !spaceDetailLoading.peek().has(sp.id)) void loadSpaceDetail(sp.id);
                  }}>
                  <Icon name={symbolIcon(sp.icon) ?? "sparkles"} size={12} />
                  <span>{sp.name}</span>
                </button>
              );
            })}
          </div>
          {activeID ? (
            <div class="insp-space-preview">
              <div class="insp-space-preview-bar">
                <span class="insp-space-preview-title">{detail?.space.name ?? activeSpace?.name ?? "Loading…"}</span>
                <button type="button" class="insp-link-btn" onClick={() => nav.openSpace(activeID)}>
                  <Icon name="arrow.up.left.and.arrow.down.right" size={12} />
                  <span>Expand</span>
                </button>
              </div>
              {detail ? (
                <SpaceFrame detail={detail} compact />
              ) : loadError && !loading ? (
                <div class="insp-space-error" role="alert" data-id="inspector.space.error">
                  <Icon name="exclamationmark.triangle" size={18} class="orange" />
                  <p class="insp-space-error-msg">{loadError}</p>
                  <button type="button" class="btn small primary" data-id="inspector.space.retry" onClick={() => void loadSpaceDetail(activeID)}>
                    <Icon name="arrow.clockwise" size={12} />
                    <span>Retry</span>
                  </button>
                </div>
              ) : (
                <div class="insp-empty padded" data-id="inspector.space.loading">Loading Space…</div>
              )}
            </div>
          ) : null}
        </>
      )}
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

// MARK: - Specialist Agent Inspector (Profile | Spaces | Comms)

function AgentInspector(props: { agent: SpecialistAgent }): JSX.Element {
  const { agent } = props;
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

  const reasoningCount = extractReasoningTurns(remote.selectedSession.value).length;
  const streaming = Boolean(remote.selectedSession.value?.isStreaming);

  const agentTabs = ["activity", "reasoning", "profile", "spaces", "comms"] as const;

  return (
    <aside class="inspector" aria-label={`${agent.name} Inspector`} data-id="agent.inspector.root">
      <div class="inspector-header">
        <div class="inspector-seg" role="tablist" aria-label="Agent inspector">
          {agentTabs.map((item, idx) => {
            const active = seg === item;
            const label = item === "activity" ? "Activity" : item === "reasoning" ? "Reasoning" : item === "profile" ? "Profile" : item === "spaces" ? "Spaces" : "Comms";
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
                {(item === "activity" || item === "reasoning") && streaming ? <span class="inspector-dot amber" aria-hidden="true" /> : null}
                <span>{label}</span>
                {item === "reasoning" && reasoningCount > 0 ? <span class="inspector-count">{reasoningCount}</span> : null}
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
      ) : seg === "reasoning" ? (
        <div id="agent-inspector-panel" role="tabpanel" aria-labelledby="agent-inspector-tab-reasoning" class="inspector-body"><ReasoningInspectorSegment /></div>
      ) : (
      <div id="agent-inspector-panel" role="tabpanel" aria-labelledby={`agent-inspector-tab-${seg}`} class="inspector-scroll">
        {seg === "profile" ? (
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
