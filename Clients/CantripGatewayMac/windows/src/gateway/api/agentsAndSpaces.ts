// Wire types and REST API helpers for Specialist Agents, Shared Rule Library, Interactive Spaces,
// and Proactive Scout ("For You") suggestions — matching CantripRemoteAgents.swift & CantripSpacesClient.swift.
import { api, pathComponent } from "./client";
import type { RemoteSessionSummary } from "./types";

// MARK: - Specialist Agents & Shared Rule Library

export type AgentRuleKind = "guidance" | "guardrail";
export type AgentNotificationTarget = "familiar" | "cantrip" | "both";

export interface AgentGuardrailSpec {
  preset: string;
  mcpServers?: string[];
  effect?: string;
  commands?: string[];
  mcp?: string[];
  verbs?: string[];
  tools?: string[];
  kinds?: string[];
  askEveryTime?: boolean;
}

export interface AgentRuleLink {
  ruleID: string;
  paused: boolean;
}

export interface AgentCustomRule {
  id: string;
  instruction: string;
  kind: AgentRuleKind;
  category: string;
  enabled: boolean;
  guardrailSpec?: AgentGuardrailSpec | null;
  origin?: string;
  createdAt?: string;
  updatedAt?: string;
}

export interface SharedRule {
  id: string;
  title: string;
  instruction: string;
  kind: AgentRuleKind;
  category: string;
  enabled: boolean;
  autoAttachToNewAgents: boolean;
  guardrailSpec?: AgentGuardrailSpec | null;
  createdAt?: string;
  updatedAt?: string;
  linkedAgentIDs?: string[];
  activeAgentCount?: number;
  pausedAgentIDs?: string[];
}

export interface ResolvedAgentRule {
  id: string;
  source: "shared" | "custom" | string;
  sharedRuleID?: string | null;
  title: string;
  instruction: string;
  kind: AgentRuleKind;
  category: string;
  guardrailSpec?: AgentGuardrailSpec | null;
  globallyEnabled: boolean;
  locallyPaused: boolean;
  effectivelyActive: boolean;
  syncedAgentCount: number;
  origin?: string;
}

export interface SpecialistAgent {
  id: string;
  name: string;
  subtitle: string;
  icon: string;
  accent: string;
  expertise: string;
  sharedRuleLinks: AgentRuleLink[];
  customRules: AgentCustomRule[];
  allowedMCPServers: string[];
  ownedSpaceIDs: string[];
  ownedTaskIDs: string[];
  collaborateWithAgents: boolean;
  allowedCollaborators: string[];
  showInCantrip: boolean;
  canAccessCodingProjects: boolean;
  modelTier: string;
  privacyMode: string;
  notificationTarget: AgentNotificationTarget;
  sessionID?: string;
  lastActivityAt?: string;
  createdAt?: string;
  updatedAt?: string;
  activeRuleCount?: number;
  totalRuleCount?: number;
  resolvedRules?: ResolvedAgentRule[];
  isStreaming?: boolean;
  pendingInputCount?: number;
  status?: string;
}

export interface AgentCommsEvent {
  id: string;
  kind: "consult" | "delegate" | "handoff" | string;
  fromID?: string;
  fromLabel: string;
  toID: string;
  toLabel: string;
  summary: string;
  hopDepth: number;
  status: string;
  createdAt?: string;
}

export interface AgentOwnedTaskSummary {
  id: string;
  title: string;
  schedule: string;
  enabled: boolean;
  state: string;
}

export interface AgentsListResponse {
  revision: string;
  rulesRevision?: string;
  agents: SpecialistAgent[];
  sessions?: Record<string, RemoteSessionSummary>;
  availableMCPServers?: string[];
}

export interface AgentDetailResponse {
  agent: SpecialistAgent;
  resolvedRules?: ResolvedAgentRule[];
  comms?: AgentCommsEvent[];
  spaces?: SpaceSummary[];
  tasks?: AgentOwnedTaskSummary[];
  session?: RemoteSessionSummary;
  availableMCPServers?: string[];
  agentsRevision?: string;
  rulesRevision?: string;
}

export interface RulesListResponse {
  revision: string;
  rules: SharedRule[];
  totalAgents?: number;
  rule?: SharedRule;
  deleted?: boolean;
  unlinkedAgentCount?: number;
  agentsRevision?: string;
}

export interface RulePromoteResponse {
  rule: SharedRule;
  agent: AgentDetailResponse;
  rules: SharedRule[];
  rulesRevision?: string;
  agentsRevision?: string;
}

export interface AgentDraft {
  name: string;
  subtitle: string;
  icon: string;
  accent: string;
  expertise: string;
  sharedRuleLinks: AgentRuleLink[];
  customRules: AgentCustomRule[];
  allowedMCPServers: string[];
  ownedSpaceIDs: string[];
  ownedTaskIDs: string[];
  collaborateWithAgents: boolean;
  allowedCollaborators: string[];
  showInCantrip: boolean;
  canAccessCodingProjects: boolean;
  modelTier: string;
  privacyMode: string;
  notificationTarget: AgentNotificationTarget;
}

export function emptyAgentDraft(): AgentDraft {
  return {
    name: "",
    subtitle: "",
    icon: "sparkles",
    accent: "#4C9DFF",
    expertise: "",
    sharedRuleLinks: [],
    customRules: [],
    allowedMCPServers: [],
    ownedSpaceIDs: [],
    ownedTaskIDs: [],
    collaborateWithAgents: true,
    allowedCollaborators: [],
    showInCantrip: true,
    canAccessCodingProjects: false,
    modelTier: "standard",
    privacyMode: "cloudAllowed",
    notificationTarget: "familiar",
  };
}

export interface AgentDraftTurn {
  role: "user" | "assistant" | string;
  text: string;
  badges?: string[];
}

export interface AgentDraftResponse {
  draft: AgentDraft;
  assistantMessage: string;
  badges: string[];
  usedBackend: string;
}

export interface RulePolishResponse {
  instruction: string;
  title: string;
  kind: AgentRuleKind;
  category: string;
  guardrailSpec?: AgentGuardrailSpec | null;
  summary: string;
  usedBackend: string;
}

// MARK: - Interactive Spaces & Proactive Suggestions

export interface SpaceSummary {
  id: string;
  name: string;
  subtitle?: string;
  icon?: string;
  accent?: string;
  pinned: boolean;
  private?: boolean;
  sources?: string[];
  actionCount?: number;
  bundleRevision?: string;
  stateRevision?: string;
  createdAt?: string;
  updatedAt?: string;
  refreshedAt?: string;
  refreshing?: boolean;
  problems?: string[];
}

export interface SpaceBundle {
  html: string;
  css: string;
  js: string;
  revision?: string;
}

export interface SpaceAction {
  id: string;
  kind: string;
  label: string;
  symbol?: string;
  style?: string;
  confirmTitle: string;
  confirmMessage?: string;
}

export interface SpaceDetail {
  space: SpaceSummary;
  bundle: SpaceBundle;
  state: Record<string, unknown>;
  stateRevision: string;
  data: Record<string, unknown>;
  actions: SpaceAction[];
  refreshAfter: number;
}

export interface SpaceDetailResponse {
  space: SpaceSummary;
  bundle?: SpaceBundle;
  bundleUnchanged?: boolean;
  bundleRevision?: string;
  state: Record<string, unknown>;
  stateRevision: string;
  data: Record<string, unknown>;
  actions: SpaceAction[];
  refreshAfter: number;
}

export interface SpaceFetchOptions {
  knownBundleRevision?: string | null;
  revalidate?: boolean;
}

export interface SpacesListResponse {
  unchanged?: boolean;
  revision: string;
  spaces?: SpaceSummary[];
  supportsSpaceActions?: boolean;
}

export interface SpaceStateResponse {
  state: Record<string, unknown>;
  stateRevision: string;
}

export interface SpaceActionResult {
  result: string;
  url?: string;
  taskID?: string;
  message?: string;
}

export interface SuggestionAction {
  kind: string;
  label: string;
  prompt?: string;
  spaceID?: string;
  taskID?: string;
  url?: string;
}

export interface ProactiveSuggestion {
  id: string;
  topicKey: string;
  category: string;
  title: string;
  summary: string;
  whyNow?: string;
  urgency: string;
  private?: boolean;
  action: SuggestionAction;
  createdAt?: string;
  updatedAt?: string;
  expiresAt?: string;
}

export interface SuggestionConfig {
  enabled: boolean;
  intervalMinutes: number;
  quietHoursStart: number;
  quietHoursEnd: number;
  dailyPushLimit: number;
  focusGoals: string[];
  model?: string | null;
  lastScoutRunAt?: string | null;
  pushesSentToday: number;
}

export interface SuppressedTopic {
  topicKey: string;
  permanent: boolean;
  until?: string;
}

export interface SuggestionsListResponse {
  unchanged?: boolean;
  revision: string;
  suggestions?: ProactiveSuggestion[];
  snoozedCount?: number;
  config?: SuggestionConfig;
  suppressedTopics?: SuppressedTopic[];
  scoutRunning?: boolean;
}

export interface SuggestionAcceptResult {
  result: string;
  message?: string;
  spaceID?: string;
  taskID?: string;
  url?: string;
}

// MARK: - REST Client Functions

function withRev(path: string, rev?: string | null): string {
  return rev ? `${path}?revision=${encodeURIComponent(rev)}` : path;
}

export const fetchAgents = () => api<AgentsListResponse>("/api/v1/agents");
export const fetchAgentDetail = (id: string) => api<AgentDetailResponse>(`/api/v1/agents/${pathComponent(id)}`);
export const createAgent = (draft: AgentDraft) => api<AgentDetailResponse>("/api/v1/agents", { method: "POST", body: draft });
export const updateAgent = (id: string, patch: Partial<AgentDraft>) =>
  api<AgentDetailResponse>(`/api/v1/agents/${pathComponent(id)}`, { method: "PATCH", body: patch });
export const deleteAgent = (id: string) =>
  api<{ deleted?: boolean; agentsRevision?: string }>(`/api/v1/agents/${pathComponent(id)}`, { method: "DELETE" });
export const draftAgent = (prompt: string, currentDraft: AgentDraft, history: AgentDraftTurn[]) =>
  api<AgentDraftResponse>("/api/v1/agents/draft", {
    method: "POST",
    body: { prompt, currentDraft, history: history.map((h) => ({ role: h.role, text: h.text })) },
  });
export const promoteCustomRule = (agentID: string, customRuleID: string, autoAttachToNewAgents = false) =>
  api<RulePromoteResponse>(`/api/v1/agents/${pathComponent(agentID)}/rules/${pathComponent(customRuleID)}/promote`, {
    method: "POST",
    body: { autoAttachToNewAgents },
  });

export const fetchRules = () => api<RulesListResponse>("/api/v1/rules");
export const createRule = (body: Record<string, unknown>) => api<RulesListResponse>("/api/v1/rules", { method: "POST", body });
export const updateRule = (id: string, body: Record<string, unknown>) =>
  api<RulesListResponse>(`/api/v1/rules/${pathComponent(id)}`, { method: "PATCH", body });
export const deleteRule = (id: string) =>
  api<RulesListResponse>(`/api/v1/rules/${pathComponent(id)}`, { method: "DELETE" });
export const polishRule = (body: { instruction: string; kind?: AgentRuleKind; category?: string; title?: string }) =>
  api<RulePolishResponse>("/api/v1/rules/polish", { method: "POST", body });

function spaceRequestHeaders(opts?: SpaceFetchOptions): Record<string, string> | undefined {
  const headers: Record<string, string> = {};
  const rev = opts?.knownBundleRevision?.trim();
  if (rev) headers["x-cantrip-bundle-revision"] = rev;
  if (opts?.revalidate) headers["x-cantrip-space-revalidate"] = "1";
  return Object.keys(headers).length > 0 ? headers : undefined;
}

export const fetchHomeSpaces = (revision?: string | null) =>
  api<SpacesListResponse>(withRev("/api/v1/home/spaces", revision));
export const fetchHomeSpace = (id: string, opts?: SpaceFetchOptions) =>
  api<SpaceDetailResponse>(`/api/v1/home/spaces/${pathComponent(id)}`, {
    headers: spaceRequestHeaders(opts),
  });
export const updateHomeSpaceState = (
  id: string,
  payload: { patch?: Record<string, unknown>; state?: Record<string, unknown>; stateRevision?: string },
) => api<SpaceStateResponse>(`/api/v1/home/spaces/${pathComponent(id)}/state`, { method: "POST", body: payload });
export const refreshHomeSpace = (id: string, opts?: SpaceFetchOptions) =>
  api<SpaceDetailResponse>(`/api/v1/home/spaces/${pathComponent(id)}/refresh`, {
    method: "POST",
    body: {},
    headers: spaceRequestHeaders(opts),
  });
export const pinHomeSpace = (id: string, pinned: boolean) =>
  api<SpaceSummary>(`/api/v1/home/spaces/${pathComponent(id)}/pin`, { method: "POST", body: { pinned } });
export const deleteHomeSpace = (id: string) =>
  api<{ deleted: boolean }>(`/api/v1/home/spaces/${pathComponent(id)}`, { method: "DELETE" });
export const runHomeSpaceAction = (spaceID: string, actionID: string, input?: string) =>
  api<SpaceActionResult>(`/api/v1/home/spaces/${pathComponent(spaceID)}/actions/${pathComponent(actionID)}`, {
    method: "POST",
    body: { confirmed: true, ...(input ? { input } : {}) },
  });

export const fetchHomeSuggestions = (revision?: string | null) =>
  api<SuggestionsListResponse>(withRev("/api/v1/home/suggestions", revision));
export const acceptHomeSuggestion = (id: string) =>
  api<SuggestionAcceptResult>(`/api/v1/home/suggestions/${pathComponent(id)}/accept`, { method: "POST", body: {} });
export const dismissHomeSuggestion = (id: string, muteTopic = false, cooldownDays = 7) =>
  api<SuggestionsListResponse>(`/api/v1/home/suggestions/${pathComponent(id)}/dismiss`, {
    method: "POST",
    body: { muteTopic, cooldownDays },
  });
export const snoozeHomeSuggestion = (id: string, hours = 4) =>
  api<SuggestionsListResponse>(`/api/v1/home/suggestions/${pathComponent(id)}/snooze`, {
    method: "POST",
    body: { hours },
  });
export const triggerProactiveScout = () =>
  api<{ started: boolean; runID: string }>("/api/v1/home/suggestions/scout", { method: "POST", body: {} });
