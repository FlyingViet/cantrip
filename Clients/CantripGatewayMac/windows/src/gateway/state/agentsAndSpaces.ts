// Reactive state for Specialist Agents, Shared Rule Library, Interactive Spaces, and Proactive Suggestions.
import { batch, computed, signal } from "@preact/signals";
import {
  acceptHomeSuggestion as apiAcceptSuggestion,
  createAgent as apiCreateAgent,
  createRule as apiCreateRule,
  deleteAgent as apiDeleteAgent,
  deleteHomeSpace as apiDeleteSpace,
  deleteRule as apiDeleteRule,
  dismissHomeSuggestion as apiDismissSuggestion,
  draftAgent as apiDraftAgent,
  fetchAgentDetail,
  fetchAgents,
  fetchHomeSpace,
  fetchHomeSpaces,
  fetchHomeSuggestions,
  fetchRules,
  pinHomeSpace as apiPinSpace,
  polishRule as apiPolishRule,
  promoteCustomRule as apiPromoteRule,
  refreshHomeSpace as apiRefreshSpace,
  runHomeSpaceAction as apiRunSpaceAction,
  snoozeHomeSuggestion as apiSnoozeSuggestion,
  triggerProactiveScout as apiTriggerScout,
  updateAgent as apiUpdateAgent,
  updateHomeSpaceState as apiUpdateSpaceState,
  updateRule as apiUpdateRule,
  type AgentDetailResponse,
  type AgentDraft,
  type AgentDraftTurn,
  type ProactiveSuggestion,
  type SharedRule,
  type SpaceBundle,
  type SpaceDetail,
  type SpaceDetailResponse,
  type SpaceSummary,
  type SpecialistAgent,
  type SuggestionConfig,
  type SuppressedTopic,
} from "../api/agentsAndSpaces";
import { APIError } from "../api/client";
import type { RemoteSessionSummary } from "../api/types";

const UNSUPPORTED_RETRY_MS = 5 * 60_000;

export const agentsSupported = signal(false);
export const agents = signal<SpecialistAgent[]>([]);
export const agentSessions = signal<Record<string, RemoteSessionSummary>>({});
export const agentDetails = signal<Map<string, AgentDetailResponse>>(new Map());
export const availableMCPServers = signal<string[]>([]);
export const agentsError = signal<string | null>(null);

export const sharedRules = signal<SharedRule[]>([]);
export const rulesSupported = signal(false);

export const spacesSupported = signal(false);
export const spacesSupportsActions = signal(false);
export const homeSpaces = signal<SpaceSummary[]>([]);
export const spaceDetails = signal<Map<string, SpaceDetail>>(new Map());
export const spaceDetailErrors = signal<Map<string, string>>(new Map());
export const spaceDetailLoading = signal<Set<string>>(new Set());
export const spacesError = signal<string | null>(null);

export const suggestionsSupported = signal(false);
export const homeSuggestions = signal<ProactiveSuggestion[]>([]);
export const suggestionConfig = signal<SuggestionConfig | null>(null);
export const suppressedTopics = signal<SuppressedTopic[]>([]);
export const suggestionsScoutRunning = signal(false);
export const suggestionsSnoozedCount = signal(0);

/** Specialist Agents shown in Cantrip's sidebar (`showInCantrip !== false`). */
export const sidebarAgents = computed(() => agents.value.filter((a) => a.showInCantrip !== false));
/** Pinned Spaces shown at the top of the Live Inspector. */
export const pinnedSpaces = computed(() => homeSpaces.value.filter((s) => s.pinned));

let agentsRetryAt = 0;
let rulesRetryAt = 0;
let spacesRetryAt = 0;
let suggestionsRetryAt = 0;
let spacesRevision: string | null = null;
let suggestionsRevision: string | null = null;
const spaceLoadGeneration = new Map<string, number>();

export function resetAgentsAndSpaces(): void {
  agentsRetryAt = 0;
  rulesRetryAt = 0;
  spacesRetryAt = 0;
  suggestionsRetryAt = 0;
  spacesRevision = null;
  suggestionsRevision = null;
  spaceLoadGeneration.clear();
  batch(() => {
    agentsSupported.value = false;
    agents.value = [];
    agentSessions.value = {};
    agentDetails.value = new Map();
    availableMCPServers.value = [];
    agentsError.value = null;
    sharedRules.value = [];
    rulesSupported.value = false;
    spacesSupported.value = false;
    spacesSupportsActions.value = false;
    homeSpaces.value = [];
    spaceDetails.value = new Map();
    spaceDetailErrors.value = new Map();
    spaceDetailLoading.value = new Set();
    spacesError.value = null;
    suggestionsSupported.value = false;
    homeSuggestions.value = [];
    suggestionConfig.value = null;
    suppressedTopics.value = [];
    suggestionsScoutRunning.value = false;
    suggestionsSnoozedCount.value = 0;
  });
}

export async function refreshAgents(): Promise<void> {
  if (Date.now() < agentsRetryAt) return;
  try {
    const res = await fetchAgents();
    batch(() => {
      agentsSupported.value = true;
      agents.value = Array.isArray(res.agents) ? res.agents : [];
      agentSessions.value = res.sessions ?? {};
      if (Array.isArray(res.availableMCPServers)) availableMCPServers.value = res.availableMCPServers;
      agentsError.value = null;
    });
  } catch (error) {
    if (error instanceof APIError && (error.status === 404 || error.status === 405)) {
      agentsRetryAt = Date.now() + UNSUPPORTED_RETRY_MS;
      agentsSupported.value = false;
      return;
    }
    agentsError.value = (error as Error).message;
  }
}

export async function loadAgentDetail(id: string): Promise<AgentDetailResponse | null> {
  try {
    const detail = await fetchAgentDetail(id);
    const next = new Map(agentDetails.value);
    next.set(detail.agent.id, detail);
    batch(() => {
      agentDetails.value = next;
      if (Array.isArray(detail.availableMCPServers)) availableMCPServers.value = detail.availableMCPServers;
      if (detail.session) {
        agentSessions.value = { ...agentSessions.value, [detail.agent.id]: detail.session };
      }
      agents.value = agents.value.map((a) => (a.id === detail.agent.id ? detail.agent : a));
    });
    return detail;
  } catch {
    return null;
  }
}

export async function refreshRules(): Promise<void> {
  if (Date.now() < rulesRetryAt) return;
  try {
    const res = await fetchRules();
    batch(() => {
      rulesSupported.value = true;
      sharedRules.value = Array.isArray(res.rules) ? res.rules : [];
    });
  } catch (error) {
    if (error instanceof APIError && (error.status === 404 || error.status === 405)) {
      rulesRetryAt = Date.now() + UNSUPPORTED_RETRY_MS;
      rulesSupported.value = false;
    }
  }
}

export async function refreshSpaces(): Promise<void> {
  if (Date.now() < spacesRetryAt) return;
  try {
    const res = await fetchHomeSpaces(homeSpaces.value.length ? spacesRevision : null);
    if (res.unchanged) return;
    spacesRevision = res.revision;
    batch(() => {
      spacesSupported.value = true;
      spacesSupportsActions.value = Boolean(res.supportsSpaceActions);
      homeSpaces.value = Array.isArray(res.spaces) ? res.spaces : [];
      spacesError.value = null;
    });
  } catch (error) {
    if (error instanceof APIError && (error.status === 404 || error.status === 405)) {
      spacesRetryAt = Date.now() + UNSUPPORTED_RETRY_MS;
      spacesSupported.value = false;
      return;
    }
    spacesError.value = (error as Error).message;
  }
}

function mergeSpaceDetail(res: SpaceDetailResponse, existingBundle?: SpaceBundle | null): SpaceDetail {
  if (!res || !res.space || typeof res.space.id !== "string") {
    throw new Error("The host sent an incomplete Space payload.");
  }
  if (res.bundle && typeof res.bundle.html === "string") {
    return res as SpaceDetail;
  }
  const existingRev = existingBundle?.revision?.trim().toLowerCase() ?? "";
  const matchedRev =
    res.bundleUnchanged === true
    || (Boolean(existingRev) && res.bundleRevision?.trim().toLowerCase() === existingRev)
    || (Boolean(existingRev) && res.space.bundleRevision?.trim().toLowerCase() === existingRev);
  if (existingBundle && matchedRev) {
    return {
      space: res.space,
      bundle: existingBundle,
      state: res.state ?? {},
      stateRevision: res.stateRevision ?? res.space.stateRevision ?? "",
      data: res.data ?? {},
      actions: res.actions ?? [],
      refreshAfter: res.refreshAfter ?? 15,
    };
  }
  throw new Error("The host sent an incomplete Space bundle.");
}

export async function loadSpaceDetail(id: string): Promise<SpaceDetail | null> {
  const gen = (spaceLoadGeneration.get(id) ?? 0) + 1;
  spaceLoadGeneration.set(id, gen);
  batch(() => {
    if (spaceDetailErrors.value.has(id)) {
      const nextErr = new Map(spaceDetailErrors.value);
      nextErr.delete(id);
      spaceDetailErrors.value = nextErr;
    }
    const nextLoading = new Set(spaceDetailLoading.value);
    nextLoading.add(id);
    spaceDetailLoading.value = nextLoading;
  });
  try {
    const existing = spaceDetails.value.get(id);
    const knownRev = existing?.bundle?.revision ?? null;
    const raw = await fetchHomeSpace(id, { knownBundleRevision: knownRev, revalidate: true });
    const detail = mergeSpaceDetail(raw, existing?.bundle);
    if (spaceLoadGeneration.get(id) !== gen) return detail;
    batch(() => {
      const next = new Map(spaceDetails.value);
      next.set(detail.space.id, detail);
      if (detail.space.id !== id) next.set(id, detail);
      spaceDetails.value = next;
      if (spaceDetailErrors.value.has(id) || spaceDetailErrors.value.has(detail.space.id)) {
        const nextErr = new Map(spaceDetailErrors.value);
        nextErr.delete(id);
        nextErr.delete(detail.space.id);
        spaceDetailErrors.value = nextErr;
      }
      const nextLoading = new Set(spaceDetailLoading.value);
      nextLoading.delete(id);
      spaceDetailLoading.value = nextLoading;
    });
    if (detail.space.refreshing) {
      void triggerRefreshSpace(detail.space.id).catch(() => {});
    }
    return detail;
  } catch (error) {
    if (spaceLoadGeneration.get(id) !== gen) return null;
    const message = error instanceof APIError && error.status === 404
      ? "This Space is no longer on the host."
      : (error instanceof Error && error.message.trim() ? error.message : "Couldn't load Space.");
    batch(() => {
      const nextErr = new Map(spaceDetailErrors.value);
      nextErr.set(id, message);
      spaceDetailErrors.value = nextErr;
      const nextLoading = new Set(spaceDetailLoading.value);
      nextLoading.delete(id);
      spaceDetailLoading.value = nextLoading;
    });
    return null;
  }
}

export async function refreshSuggestions(): Promise<void> {
  if (Date.now() < suggestionsRetryAt) return;
  try {
    const res = await fetchHomeSuggestions(suggestionsSupported.value ? suggestionsRevision : null);
    if (res.unchanged) return;
    suggestionsRevision = res.revision;
    batch(() => {
      suggestionsSupported.value = true;
      homeSuggestions.value = Array.isArray(res.suggestions) ? res.suggestions : [];
      suggestionConfig.value = res.config ?? suggestionConfig.value;
      suppressedTopics.value = Array.isArray(res.suppressedTopics) ? res.suppressedTopics : [];
      suggestionsScoutRunning.value = Boolean(res.scoutRunning);
      suggestionsSnoozedCount.value = res.snoozedCount ?? 0;
    });
  } catch (error) {
    if (error instanceof APIError && (error.status === 404 || error.status === 405)) {
      suggestionsRetryAt = Date.now() + UNSUPPORTED_RETRY_MS;
      suggestionsSupported.value = false;
    }
  }
}

export async function refreshInspectorExtras(): Promise<void> {
  await Promise.all([refreshAgents(), refreshRules(), refreshSpaces(), refreshSuggestions()]);
}

// MARK: - Mutations

export async function saveNewAgent(draft: AgentDraft): Promise<AgentDetailResponse> {
  const created = await apiCreateAgent(draft);
  const next = new Map(agentDetails.value);
  next.set(created.agent.id, created);
  batch(() => {
    agentsSupported.value = true;
    agents.value = [...agents.value.filter((a) => a.id !== created.agent.id), created.agent];
    agentDetails.value = next;
    if (created.session) agentSessions.value = { ...agentSessions.value, [created.agent.id]: created.session };
  });
  void refreshRules();
  return created;
}

export async function patchAgent(id: string, patch: Partial<AgentDraft>): Promise<AgentDetailResponse> {
  const updated = await apiUpdateAgent(id, patch);
  const next = new Map(agentDetails.value);
  next.set(updated.agent.id, updated);
  batch(() => {
    agents.value = agents.value.map((a) => (a.id === updated.agent.id ? updated.agent : a));
    agentDetails.value = next;
    if (updated.session) agentSessions.value = { ...agentSessions.value, [updated.agent.id]: updated.session };
  });
  void refreshRules();
  return updated;
}

export async function removeAgent(id: string): Promise<void> {
  await apiDeleteAgent(id);
  const next = new Map(agentDetails.value);
  next.delete(id);
  batch(() => {
    agents.value = agents.value.filter((a) => a.id !== id);
    agentDetails.value = next;
  });
  void refreshRules();
}

export const runAgentDraft = (prompt: string, currentDraft: AgentDraft, history: AgentDraftTurn[]) =>
  apiDraftAgent(prompt, currentDraft, history);

export async function promoteAgentCustomRule(agentID: string, customRuleID: string, autoAttach = false) {
  const res = await apiPromoteRule(agentID, customRuleID, autoAttach);
  const next = new Map(agentDetails.value);
  next.set(res.agent.agent.id, res.agent);
  batch(() => {
    sharedRules.value = res.rules;
    agentDetails.value = next;
    agents.value = agents.value.map((a) => (a.id === res.agent.agent.id ? res.agent.agent : a));
  });
  return res;
}

export async function saveNewRule(body: Record<string, unknown>) {
  const res = await apiCreateRule(body);
  sharedRules.value = res.rules;
  void refreshAgents();
  return res;
}

export async function patchRule(id: string, body: Record<string, unknown>) {
  const res = await apiUpdateRule(id, body);
  sharedRules.value = res.rules;
  void refreshAgents();
  return res;
}

export async function removeRule(id: string) {
  const res = await apiDeleteRule(id);
  sharedRules.value = res.rules;
  void refreshAgents();
  return res;
}

export const runPolishRule = apiPolishRule;

export async function saveSpaceState(
  spaceID: string,
  payload: { patch?: Record<string, unknown>; state?: Record<string, unknown>; stateRevision?: string },
) {
  const res = await apiUpdateSpaceState(spaceID, payload);
  const existing = spaceDetails.value.get(spaceID);
  if (existing) {
    const next = new Map(spaceDetails.value);
    next.set(spaceID, { ...existing, state: res.state, stateRevision: res.stateRevision });
    spaceDetails.value = next;
  }
  return res;
}

export async function triggerRefreshSpace(spaceID: string): Promise<SpaceDetail> {
  const existing = spaceDetails.value.get(spaceID);
  const raw = await apiRefreshSpace(spaceID, { knownBundleRevision: existing?.bundle?.revision ?? null });
  const detail = mergeSpaceDetail(raw, existing?.bundle);
  const next = new Map(spaceDetails.value);
  next.set(detail.space.id, detail);
  batch(() => {
    spaceDetails.value = next;
    if (spaceDetailErrors.value.has(spaceID) || spaceDetailErrors.value.has(detail.space.id)) {
      const nextErr = new Map(spaceDetailErrors.value);
      nextErr.delete(spaceID);
      nextErr.delete(detail.space.id);
      spaceDetailErrors.value = nextErr;
    }
    homeSpaces.value = homeSpaces.value.map((s) => (s.id === detail.space.id ? detail.space : s));
  });
  return detail;
}

export async function togglePinSpace(spaceID: string, pinned: boolean): Promise<SpaceSummary> {
  const summary = await apiPinSpace(spaceID, pinned);
  homeSpaces.value = homeSpaces.value.map((s) => (s.id === summary.id ? summary : s));
  const existing = spaceDetails.value.get(spaceID);
  if (existing) {
    const next = new Map(spaceDetails.value);
    next.set(spaceID, { ...existing, space: summary });
    spaceDetails.value = next;
  }
  return summary;
}

export async function removeSpace(spaceID: string): Promise<void> {
  await apiDeleteSpace(spaceID);
  const next = new Map(spaceDetails.value);
  next.delete(spaceID);
  spaceLoadGeneration.delete(spaceID);
  batch(() => {
    spaceDetails.value = next;
    if (spaceDetailErrors.value.has(spaceID)) {
      const nextErr = new Map(spaceDetailErrors.value);
      nextErr.delete(spaceID);
      spaceDetailErrors.value = nextErr;
    }
    if (spaceDetailLoading.value.has(spaceID)) {
      const nextLoading = new Set(spaceDetailLoading.value);
      nextLoading.delete(spaceID);
      spaceDetailLoading.value = nextLoading;
    }
    homeSpaces.value = homeSpaces.value.filter((s) => s.id !== spaceID);
  });
}

export const executeSpaceAction = apiRunSpaceAction;

export async function acceptSuggestion(id: string) {
  const res = await apiAcceptSuggestion(id);
  homeSuggestions.value = homeSuggestions.value.filter((s) => s.id !== id);
  return res;
}

export async function dismissSuggestion(id: string, muteTopic = false) {
  const res = await apiDismissSuggestion(id, muteTopic);
  suggestionsRevision = res.revision;
  homeSuggestions.value = res.suggestions ?? [];
  suppressedTopics.value = res.suppressedTopics ?? suppressedTopics.value;
}

export async function snoozeSuggestion(id: string, hours = 4) {
  const res = await apiSnoozeSuggestion(id, hours);
  suggestionsRevision = res.revision;
  homeSuggestions.value = res.suggestions ?? [];
  suggestionsSnoozedCount.value = res.snoozedCount ?? suggestionsSnoozedCount.value;
}

export async function runScoutNow() {
  suggestionsScoutRunning.value = true;
  try {
    return await apiTriggerScout();
  } finally {
    void refreshSuggestions();
  }
}

/** Matches a Space-ready callout in a Home reply (e.g. `Space ready: **My Dashboard**`) to a known Space. */
export function matchMentionedSpace(text: string, spaces: SpaceSummary[]): SpaceSummary | null {
  if (!text || !spaces.length) return null;
  const match = text.match(/Space\s+(?:ready|updated|created):\s*\*\*([^*\n]{1,100})\*\*/i);
  if (!match) return null;
  const name = match[1].trim().toLowerCase();
  return spaces.find((s) => s.name.trim().toLowerCase() === name) ?? null;
}
