// The paired Mac's state, polled like the Mac app's CantripRemoteModel (CantripRemote.swift):
// the tab list every 1.5 s while busy / 5 s idle / 15 s behind other windows, the shown session's
// transcript only when its historyRevision changes, and Home's tasks, artifacts and Upcoming with revisions.
import { batch, computed, signal } from "@preact/signals";
import {
  api, APIError, captureGoalTelemetry as apiCaptureGoalTelemetry, childConversation as fetchChildConversation,
  clearRevalidatedReads, goalAction as apiGoalAction, homeDecisions as apiHomeDecisions, homeGoals as apiHomeGoals,
  homeLeases as apiHomeLeases, onWritesChanged, pathComponent, releaseLease as apiReleaseLease,
  resolveDecision as apiResolveDecision,
} from "../api/client";
import type {
  ClusterDevice, TabPlacementResponse,
  CantripGoal, ChildTabAction, DeleteMessageRequest, ForkQueuedResponse, GoalDecision, HomeArtifactsResponse,
  HomeArtifactsSnapshot, HomeBackgroundSnapshot, HomeInputGroup, HomeTasksResponse, HomeUpcomingItem, HomeViewSummary,
  HomeTasksSnapshot, InputAnswerRequest, MoveTabResponse, PagedRemoteSessionDetail, RemoteMessage, RemoteReasoningStep,
  RemoteSessionSummary, ResourceDefinition, ResourceLease, ResourceMemoryStatus, SendMessageRequest, SessionResponse,
  SessionsListResponse, SessionUpdateResponse, SubagentCancelResponse, TabSection, TabSectionsResponse,
} from "../api/types";
import { bridge, type HostStatus, type HostSummary } from "../bridge";
import { parseDecisionsResponse, parseGoalsResponse, parseLeasesResponse, pendingDecisionsOf } from "./autonomy";
import {
  agentSessions,
  refreshAgents,
  refreshInspectorExtras,
  refreshRules,
  refreshSpaces,
  refreshSuggestions,
  resetAgentsAndSpaces,
} from "./agentsAndSpaces";
import { refreshApprovals, resetApprovals } from "./approvals";
import { deletedSet, isDeleted, withoutDeleted } from "./deleteMessage";
import { settleBackgroundAgents } from "./backgroundAgents";
import { movedSections } from "./sections";
import { plainMentions, plainMentionsDeep, plainSession } from "./tabMentions";
import { dropDeletedMessages, resetThreads } from "./threads";
import { messageLocation } from "./location";
import { parseUpcoming, upcomingPath } from "./upcoming";
import { parseViews, supportsViews, viewsPath } from "./views";
import { type HomeLiveCards, liveCardsNeeded, liveCardsPath, parseLiveCards, tasksPath, updatingKey } from "./liveCards";
import { privateMascotLoader } from "./privateMascot";
import { observeHostMascot, resetHostMascot } from "./hostMascot";

export type Detail = PagedRemoteSessionDetail;

export type ConnectionState = "connecting" | "connected" | "reconnecting";

export const connection = signal<{ state: ConnectionState; route: string; message: string }>({
  state: "connecting", route: bridge.status.route, message: "",
});
export const hostStatus = signal<HostStatus>(bridge.status);
export const hostServers = signal<HostSummary[]>(bridge.servers ?? []);
export const isLocalHost = computed(() => Boolean(hostStatus.value.isLocal));
export const isFallbackRoute = computed(() => Boolean(hostStatus.value.isFallback));
export const sessions = signal<RemoteSessionSummary[]>([]);
/** Sections the Mac groups its tabs into, in order (empty: one flat list). */
export const tabSections = signal<TabSection[]>([]);
export const supportsTabSections = signal(false);
/** The cluster's Macs a tab can run on; empty with a single one. */
export const clusterDevices = signal<ClusterDevice[]>([]);
export const homeSummary = signal<RemoteSessionSummary | null>(null);
export const homeInputs = signal<HomeInputGroup[]>([]);
export const listed = signal(false);
/** Mac apps agents use in the background right now; 0 from Macs that can't. */
export const agentWindowCount = signal(0);
/** When the request behind the current `sessions` list started (ms). */
export const listedAt = signal(0);
export const details = signal<ReadonlyMap<string, Detail>>(new Map());
/** The session the chat shows: Home's, or the open tab's. */
export const selectedID = signal<string | null>(null);
export const errorMessage = signal<string | null>(null);
export const detailError = signal<string | null>(null);
export const isMutating = signal(false);
export const isRefreshing = signal(false);
export const pendingWrites = signal(0);
export const stoppingID = signal<string | null>(null);
export const homeTasks = signal<HomeTasksSnapshot | null>(null);
/** Current versions of the latest runs' live cards (state/liveCards); null until read. */
export const homeLiveCards = signal<HomeLiveCards | null>(null);
export const homeTasksError = signal<string | null>(null);
export const homeArtifacts = signal<HomeArtifactsSnapshot | null>(null);
/** Home's views, pinned first (docs/views.md); null until loaded or while the Mac doesn't serve them (`supportsViews`). */
export const homeViews = signal<HomeViewSummary[] | null>(null);
export const homeViewsError = signal<string | null>(null);
/** Home's Upcoming list (docs/cantrip-home.md "Upcoming"), in the Mac's order; null until loaded or while the Mac doesn't serve it. */
export const homeUpcoming = signal<HomeUpcomingItem[] | null>(null);
export const homeUpcomingError = signal<string | null>(null);
export const homeArtifactsError = signal<string | null>(null);
export const homeBackground = signal<HomeBackgroundSnapshot | null>(null);
export const homeBackgroundError = signal<string | null>(null);
/** Goal-Driven Autonomy (Phase 1 & Phase 2: Goals, Decisions, Resource Leases). */
export const homeGoals = signal<CantripGoal[]>([]);
export const homeGoalsSupported = signal(false);
export const homeGoalsError = signal<string | null>(null);
export const homeGoalChangingID = signal<string | null>(null);
export const homeDecisions = signal<GoalDecision[]>([]);
export const homeDecisionsSupported = signal(false);
export const homeDecisionsError = signal<string | null>(null);
export const homeDecisionResolvingID = signal<string | null>(null);
export const pendingDecisionsCount = computed(() => pendingDecisionsOf(homeDecisions.value).length);
export const homeLeases = signal<ResourceLease[]>([]);
export const homeLeaseDefinitions = signal<ResourceDefinition[]>([]);
export const homeLeaseMemory = signal<ResourceMemoryStatus | null>(null);
export const homeHardwareGates = signal<import("../api/types").HardwareGateEvaluation[]>([]);
export const homeLeasesSupported = signal(false);
export const homeLeasesError = signal<string | null>(null);
export const homeLeaseReleasingID = signal<string | null>(null);
/** Per session: loading older history, or why it failed (automatic loading then waits for Retry). */
export const historyState = signal<ReadonlyMap<string, { loading: boolean; error: string | null }>>(new Map());
/** Sessions whose older history the user loaded; polls then keep it instead of trimming. */
const expanded = new Set<string>();

onWritesChanged((count) => { pendingWrites.value = count; });
bridge.onStatus((status) => { hostStatus.value = status; });
bridge.onServers?.((servers) => { hostServers.value = servers; });

/** "This PC" or "my-mac.tailnet.ts.net": the active host/route label shown in the sidebar footer. */
export const endpointHost = computed(() => {
  const status = hostStatus.value;
  if (status.isLocal) return status.server || "This PC";
  const match = /\(([^)]+)\)\s*$/.exec(status.route);
  return match ? match[1] : status.server || "Your Mac";
});
export const isConnected = computed(() => connection.value.state === "connected");
export const homeID = computed(() => homeSummary.value?.id ?? null);
export const isHomeSelected = computed(() => selectedID.value !== null && selectedID.value === homeID.value);
/** The shown session's detail, else its listed summary while the detail loads. */
export const selectedSession = computed<Detail | RemoteSessionSummary | null>(() => {
  const id = selectedID.value;
  if (!id) return null;
  return details.value.get(id)
    ?? (id === homeID.value ? homeSummary.value : sessions.value.find((item) => item.id === id))
    ?? Object.values(agentSessions.value).find((item) => item.id === id)
    ?? null;
});
export const selectedDetail = computed<Detail | null>(() => (selectedID.value ? details.value.get(selectedID.value) ?? null : null));

export function tabTitle(session: Pick<RemoteSessionSummary, "title" | "customTitle"> | null | undefined): string {
  if (!session) return "Tab";
  const custom = session.customTitle?.trim();
  return plainMentions(custom || session.title || "Tab");
}

// MARK: Polling

let timer: ReturnType<typeof setTimeout> | null = null;
let running: Promise<void> | null = null;
let again = false;
let frontmost = bridge.focused;
let homeDataWanted = true;
let inspectorWanted = false;
let lastSuccess = 0;
let detailGeneration = 0;

export function setFrontmost(value: boolean): void {
  const wasBehind = !frontmost;
  frontmost = value;
  if (value && wasBehind) refreshNow();
  else schedule();
}

/** Home's tasks, artifacts and background refresh with each poll while Home is showing. */
export function setHomeDataWanted(value: boolean): void {
  homeDataWanted = value;
}

/** Right Inspector pane visible: keep Upcoming, Goals, Leases, Spaces, and Proactive Suggestions fresh. */
export function setInspectorWanted(value: boolean): void {
  inspectorWanted = value;
}

function busy(): boolean {
  const id = selectedID.value;
  const detail = id ? details.value.get(id) : null;
  const summary = id === homeID.value ? homeSummary.value : sessions.value.find((item) => item.id === id);
  return Boolean(detail?.isStreaming || (detail?.queuedCount ?? 0) > 0 || summary?.isStreaming || (summary?.queuedCount ?? 0) > 0)
    || detailError.value !== null || connection.value.state !== "connected";
}

function pollDelay(): number {
  const delay = busy() ? 1500 : 5000;
  return frontmost ? delay : Math.max(delay, 15000);
}

function schedule(): void {
  if (timer) clearTimeout(timer);
  timer = null;
  if (document.visibilityState === "hidden") return;
  timer = setTimeout(() => void refresh(), pollDelay());
}

document.addEventListener("visibilitychange", () => {
  if (document.visibilityState === "hidden") {
    if (timer) clearTimeout(timer);
    timer = null;
  } else refreshNow();
});

export function refreshNow(): Promise<void> {
  return refresh();
}

export function refresh(): Promise<void> {
  if (running) {
    again = true;
    return running;
  }
  running = (async () => {
    isRefreshing.value = true;
    do {
      again = false;
      await refreshOnce();
    } while (again);
  })().finally(() => {
    running = null;
    isRefreshing.value = false;
    schedule();
  });
  return running;
}

async function refreshOnce(): Promise<void> {
  let list: SessionsListResponse;
  const mascotConnection = privateMascotLoader.connectionEpoch;
  const requestedAt = Date.now();
  try {
    list = plainList(await api<SessionsListResponse>("/api/v1/sessions"));
  } catch (error) {
    if (mascotConnection !== privateMascotLoader.connectionEpoch) return;
    failed(error);
    return;
  }
  if (mascotConnection !== privateMascotLoader.connectionEpoch) return;
  privateMascotLoader.observe(list.privateMascotRevision, list.privateMascotError);
  observeHostMascot(list.mascotProfile, list.mascotCatalogRevision);
  lastSuccess = Date.now();
  batch(() => {
    connection.value = { state: "connected", route: hostStatus.value.route, message: "" };
    errorMessage.value = null;
    sessions.value = list.sessions;
    tabSections.value = list.sections ?? [];
    supportsTabSections.value = list.supportsTabSections === true;
    clusterDevices.value = list.devices ?? [];
    homeSummary.value = list.home ?? null;
    homeInputs.value = list.homeInputs ?? [];
    listed.value = true;
    agentWindowCount.value = list.agentWindows ?? 0;
    listedAt.value = requestedAt;
    // Drop details for tabs that closed (Home and the shown session stay).
    const keep = new Set([...list.sessions.map((item) => item.id), list.home?.id, selectedID.value].filter(Boolean) as string[]);
    if ([...details.value.keys()].some((id) => !keep.has(id))) {
      details.value = new Map([...details.value].filter(([id]) => keep.has(id)));
    }
    dropDeleted(list.home ? [...list.sessions, list.home] : list.sessions);
  });
  reportSettings(list);
  void refreshApprovals(list.approvalsRevision);
  const id = selectedID.value;
  if (id) {
    const summary = id === list.home?.id ? list.home : list.sessions.find((item) => item.id === id);
    const cached = details.value.get(id);
    if (!cached || !summary || cached.historyRevision !== summary.historyRevision) await fetchDetail(id, cached?.historyRevision);
  }
  if (homeDataWanted && list.home) await refreshHomeData();
  else if (inspectorWanted && list.home) await Promise.all([refreshDecisions(), refreshGoals(), refreshLeases(), refreshUpcoming(), refreshInspectorExtras()]);
  else await refreshAgents();
}

let reportedSettings = "";

/** An open Settings window reloads the Mac's settings when their revision moves (or hides them on an older Mac). */
function reportSettings(list: SessionsListResponse): void {
  const info = { supportsSettings: list.supportsSettings === true, settingsRevision: list.settingsRevision ?? "" };
  const key = JSON.stringify(info);
  if (key === reportedSettings) return;
  reportedSettings = key;
  bridge.reportSettings?.(info);
}

/** Titles (a tab's can come from its first message), previews and labels read tab mentions as "@Label". */
function plainList(list: SessionsListResponse): SessionsListResponse {
  return {
    ...list,
    sessions: list.sessions.map(plainSession),
    home: list.home ? plainSession(list.home) : list.home,
    homeInputs: list.homeInputs ? plainMentionsDeep(list.homeInputs) : list.homeInputs,
  };
}

function failed(error: unknown): void {
  const message = error instanceof Error ? error.message : String(error);
  batch(() => {
    const stale = Date.now() - lastSuccess > Math.max(10000, pollDelay() + 5000);
    if (!listed.value || stale || (error instanceof APIError && error.status === 401)) {
      connection.value = { state: listed.value ? "reconnecting" : "connecting", route: hostStatus.value.route, message };
    }
    errorMessage.value = error instanceof APIError && error.status === 401
      ? "The Mac rejected this PC's pairing token. Pair again in Settings."
      : message;
  });
}

async function fetchDetail(id: string, revision?: string): Promise<void> {
  const generation = ++detailGeneration;
  try {
    const suffix = revision ? `?revision=${encodeURIComponent(revision)}` : "";
    const data = await api<SessionUpdateResponse>(`/api/v1/sessions/${pathComponent(id)}${suffix}`, { recent: true });
    if (generation !== detailGeneration && selectedID.value !== id) return;
    detailError.value = null;
    if ("session" in data) apply(data.session);
  } catch (error) {
    if (selectedID.value !== id) return;
    detailError.value = error instanceof APIError && error.status === 404
      ? "This conversation is no longer on the Mac."
      : `Couldn't update this conversation: ${(error as Error).message}`;
  }
}

/** Max shown messages kept in the active open tab before rolling trim (`CantripHistoryWindow.maximumShownMessages`). */
const MAXIMUM_SHOWN_MESSAGES = 150;

/** Index of the first message of the last `groups` exchanges (as the web client and Mac do). */
function historySuffix(messages: RemoteMessage[], groups: number): RemoteMessage[] {
  const prompts = messages.flatMap((message, index) => (message.role === "user" ? [index] : []));
  return prompts.length > groups ? messages.slice(prompts[prompts.length - groups]) : messages;
}

/** Merges a session from the Mac into the cache (matching CantripRemoteModel.apply). */
export function apply(received: Detail, options: { keepOlder?: boolean } = {}): void {
  const session = plainSession(received);
  const cached = details.value.get(session.id);
  const startChanged = Boolean(cached && cached.historyStartID !== session.historyStartID);
  if (startChanged) setHistory(session.id, null);

  let next: Detail = session;
  let stitched = false;
  if (cached && session.historyStartID && cached.messages.length > 0) {
    let prior = cached.messages;
    let priorOlder = cached.hasOlderMessages;
    let canMerge = !startChanged;
    if (startChanged && session.historyStartID !== "empty") {
      const trimIdx = prior.findIndex((message) => message.id === session.historyStartID);
      if (trimIdx >= 0) {
        prior = prior.slice(trimIdx);
        priorOlder = false;
        canMerge = true;
      } else if (session.previousMessageID && prior.some((message) => message.id === session.previousMessageID)) {
        canMerge = true;
      }
    }
    if (canMerge) {
      const firstID = session.messages[0]?.id;
      const overlap = firstID ? prior.findIndex((message) => message.id === firstID) : -1;
      let anchor = -1;
      if (overlap < 0 && session.previousMessageID) {
        for (let i = prior.length - 1; i >= 0; i--) {
          if (prior[i].id === session.previousMessageID) {
            anchor = i;
            break;
          }
        }
      }
      const cut = overlap >= 0 ? overlap : (anchor >= 0 ? anchor + 1 : -1);
      if (cut >= 0) {
        const incoming = new Set(session.messages.map((message) => message.id));
        next = {
          ...session,
          messages: [...prior.slice(0, cut).filter((message) => !incoming.has(message.id)), ...session.messages],
          hasOlderMessages: priorOlder,
        };
        stitched = true;
      }
    }
  }
  if (startChanged && !stitched) {
    expanded.delete(session.id);
  }
  const deleted = deletedSet(session.deletedMessageIDs);
  next = { ...next, messages: withoutDeleted(next.messages, deleted) };
  const keepsShownMessages = stitched && session.id === selectedID.value && next.messages.length <= MAXIMUM_SHOWN_MESSAGES;
  if (stitched && session.id === selectedID.value && !expanded.has(session.id) && !options.keepOlder
      && next.messages.length > MAXIMUM_SHOWN_MESSAGES) {
    let start = next.messages.length - MAXIMUM_SHOWN_MESSAGES;
    if (next.messages[start]?.role !== "user") {
      for (let i = start - 1; i >= 0; i--) {
        if (next.messages[i].role === "user") {
          start = i;
          break;
        }
      }
    }
    if (start > 0) next = { ...next, messages: next.messages.slice(start), hasOlderMessages: true };
  } else if (!expanded.has(session.id) && !options.keepOlder && !keepsShownMessages) {
    const bounded = historySuffix(next.messages, 3);
    if (bounded.length < next.messages.length) next = { ...next, messages: bounded, hasOlderMessages: true };
    if (!next.messages.some((message) => message.role === "user") && next.messages.length > 120) {
      next = { ...next, messages: next.messages.slice(-120), hasOlderMessages: true };
    }
  }
  const settled = settleBackgroundAgents(next.messages, session.backgroundTaskIDs);
  if (settled !== next.messages) next = { ...next, messages: settled };
  const map = new Map(details.value);
  map.delete(session.id);
  map.set(session.id, next);
  const pinned = new Set([selectedID.value, homeID.value]);
  for (const key of map.keys()) {
    if (map.size <= 6) break;
    if (!pinned.has(key)) map.delete(key);
  }
  batch(() => {
    details.value = map;
    dropDeletedMessages(deleted);
    // Keep the listed summary in step with the detail.
    if (sessions.value.some((item) => item.id === session.id)) {
      sessions.value = sessions.value.map((item) => (item.id === session.id ? summaryOf(session, item) : item));
    } else if (homeSummary.value?.id === session.id) {
      homeSummary.value = summaryOf(session, homeSummary.value);
    }
  });
}

function summaryOf(session: Detail, previous: RemoteSessionSummary): RemoteSessionSummary {
  const { messages: _messages, queued: _queued, historyStartID: _start, hasOlderMessages: _older, previousMessageID: _prev, threadReplies: _replies, ...summary } = session;
  return { ...previous, ...summary };
}

/** Removes messages deleted on the Mac (from any device) from the cached transcripts and threads of these sessions. */
function dropDeleted(summaries: readonly Pick<RemoteSessionSummary, "id" | "deletedMessageIDs">[]): void {
  let map: Map<string, Detail> | null = null;
  for (const summary of summaries) {
    const deleted = deletedSet(summary.deletedMessageIDs);
    if (!deleted.size) continue;
    dropDeletedMessages(deleted);
    const cached = (map ?? details.value).get(summary.id);
    if (!cached) continue;
    const messages = withoutDeleted(cached.messages, deleted);
    if (messages === cached.messages) continue;
    map ??= new Map(details.value);
    map.set(summary.id, { ...cached, messages });
  }
  if (map) details.value = map;
}

function setHistory(id: string, value: { loading: boolean; error: string | null } | null): void {
  const map = new Map(historyState.value);
  if (value) map.set(id, value);
  else map.delete(id);
  historyState.value = map;
}

/** Reasoning text loaded for replies that came with step titles only, by session and message. */
const reasoningTexts = new Map<string, RemoteReasoningStep[]>();

/** A reply's reasoning steps in full (it came with titles only); a reply still being written is read again. */
const stepDetailsCache = new Map<string, { input?: string; output?: string }>();

/** Loads full input/output for a compacted tool step or build log (`GET …/messages/<id>/steps/<step>`). */
export async function stepDetail(
  sessionID: string,
  messageID: string,
  stepID: string,
): Promise<{ input?: string; output?: string } | null> {
  const key = `${sessionID}/${messageID}/${stepID}`;
  const kept = stepDetailsCache.get(key);
  if (kept) return kept;
  const data = await api<{ step?: { input?: string; output?: string } }>(
    `/api/v1/sessions/${pathComponent(sessionID)}/messages/${pathComponent(messageID)}/steps/${pathComponent(stepID)}`,
  );
  if (!data.step) return null;
  stepDetailsCache.set(key, data.step);
  if (stepDetailsCache.size > 120) stepDetailsCache.delete(stepDetailsCache.keys().next().value!);
  return data.step;
}

export async function reasoningSteps(sessionID: string, messageID: string, live: boolean): Promise<RemoteReasoningStep[]> {
  const key = `${sessionID}/${messageID}`;
  const kept = reasoningTexts.get(key);
  if (kept && !live) return kept;
  const data = await api<{ reasoning: RemoteReasoningStep[] }>(
    `/api/v1/sessions/${pathComponent(sessionID)}/messages/${pathComponent(messageID)}/reasoning`);
  const steps = Array.isArray(data.reasoning) ? data.reasoning : [];
  reasoningTexts.set(key, steps);
  if (reasoningTexts.size > 100) reasoningTexts.delete(reasoningTexts.keys().next().value!);
  return steps;
}

/** `titles` with the text of `loaded` steps, by step number; steps newer than what loaded keep their title alone. */
export function mergedReasoning(titles: RemoteReasoningStep[], loaded: RemoteReasoningStep[] | null): RemoteReasoningStep[] {
  if (!loaded?.length) return titles;
  const byNumber = new Map(loaded.map((step, index) => [step.number ?? index + 1, step] as const));
  const merged = titles.map((step, index) => (step.text ? step : byNumber.get(step.number ?? index + 1) ?? step));
  return merged.length >= loaded.length ? merged : loaded;
}

/** Loads the page of messages before the oldest one shown (GET …?before=). */
export async function loadOlder(id: string, automatically = false): Promise<boolean> {
  const current = details.value.get(id);
  const state = historyState.value.get(id);
  const before = current?.messages[0]?.id;
  if (!current?.hasOlderMessages || !before || state?.loading || (automatically && state?.error)) return false;
  setHistory(id, { loading: true, error: null });
  try {
    const data = await api<SessionResponse>(`/api/v1/sessions/${pathComponent(id)}?before=${encodeURIComponent(before)}`);
    const latest = details.value.get(id);
    if (!latest || latest.historyStartID !== data.session.historyStartID || latest.messages[0]?.id !== before) {
      setHistory(id, null);
      return false;
    }
    const known = new Set(latest.messages.map((message) => message.id));
    const deleted = deletedSet([...(latest.deletedMessageIDs ?? []), ...(data.session.deletedMessageIDs ?? [])]);
    const received = data.session.messages.filter((message) => !known.has(message.id) && !isDeleted(message.id, deleted));
    if (!received.length && data.session.hasOlderMessages !== false) throw new Error("The Mac sent an empty page.");
    expanded.add(id);
    const map = new Map(details.value);
    map.set(id, {
      ...latest,
      messages: settleBackgroundAgents([...received, ...latest.messages], latest.backgroundTaskIDs),
      hasOlderMessages: data.session.hasOlderMessages === true,
    });
    details.value = map;
    setHistory(id, null);
    return true;
  } catch (error) {
    setHistory(id, { loading: false, error: `Couldn't load older messages: ${(error as Error).message}` });
    return false;
  }
}

/** Shows a session: its cached transcript at once, then a fresh copy from the Mac. */
export function select(id: string | null): void {
  if (selectedID.value === id) return;
  batch(() => {
    selectedID.value = id;
    detailError.value = null;
  });
  if (id) void fetchDetail(id).then(() => schedule());
}

// MARK: Home data

let tasksRevision: string | null = null;
let artifactsRevision: string | null = null;
let viewsRevision: string | null = null;
let upcomingRevision: string | null = null;
let goalsRevision: string | null = null;
let decisionsRevision: string | null = null;
let leasesRevision: string | null = null;
/** Upcoming/Goals/Leases poll only while Tasks shows. */
let upcomingWanted = false;
/** Hosts without an optional endpoint (404/405) are asked again only after this. */
let upcomingRetryAt = 0;
let goalsRetryAt = 0;
let decisionsRetryAt = 0;
let leasesRetryAt = 0;
const UPCOMING_RETRY_MS = 5 * 60_000;
/** Bumped by every list an action answers, so a poll that started before it can't put the old list back. */
let upcomingGeneration = 0;
let goalsGeneration = 0;
let decisionsGeneration = 0;
let leasesGeneration = 0;

export async function refreshHomeData(): Promise<void> {
  await Promise.all([
    refreshTasks().then(() => Promise.all([refreshViews(), refreshLiveCards()])),
    refreshArtifacts(),
    refreshDecisions(),
    refreshAgents(),
    refreshRules(),
    refreshSpaces(),
    refreshSuggestions(),
    (upcomingWanted || inspectorWanted) ? refreshUpcoming() : null,
    (upcomingWanted || inspectorWanted) ? refreshGoals() : null,
    (upcomingWanted || inspectorWanted) ? refreshLeases() : null,
  ]);
  const home = details.value.get(homeID.value ?? "") ?? homeSummary.value;
  if ((home?.backgroundInputCount ?? 0) > 0 || homeBackground.value?.runs.some(needsInput)) await refreshBackground();
}

export async function refreshTasks(): Promise<void> {
  try {
    const data = await api<HomeTasksResponse>(tasksPath(homeTasks.value ? tasksRevision : null));
    homeTasksError.value = null;
    if ("tasks" in data) {
      tasksRevision = data.revision;
      homeTasks.value = data;
    }
  } catch (error) {
    homeTasksError.value = `Couldn't load tasks: ${(error as Error).message}`;
  }
}

let liveUpdatingKey = "";

/** The latest runs' live cards, with their revision; only while one has a card the Mac keeps current. */
export async function refreshLiveCards(): Promise<void> {
  const tasks = homeTasks.value?.tasks;
  if (!liveCardsNeeded(tasks, homeLiveCards.value)) return;
  try {
    const live = parseLiveCards(await api<unknown>(liveCardsPath(homeLiveCards.value?.revision)));
    if (live) homeLiveCards.value = live;
    // Unchanged, but a card may have gone out of date since it was drawn.
    const key = updatingKey(homeTasks.value?.tasks, homeLiveCards.value);
    if (!live && key !== liveUpdatingKey && homeLiveCards.value) homeLiveCards.value = { ...homeLiveCards.value };
    liveUpdatingKey = key;
  } catch {
    // The cards keep showing as they were, marked updating once out of date.
  }
}

/** The views list, with its revision; only while the tasks snapshot says the Mac serves views. */
export async function refreshViews(): Promise<void> {
  if (!supportsViews(homeTasks.value)) {
    homeViews.value = null;
    homeViewsError.value = null;
    viewsRevision = null;
    return;
  }
  try {
    const parsed = parseViews(await api<unknown>(viewsPath(homeViews.value ? viewsRevision : null)));
    homeViewsError.value = null;
    viewsRevision = parsed.revision;
    if (!parsed.unchanged) homeViews.value = parsed.views;
  } catch (error) {
    homeViewsError.value = `Couldn't load views: ${(error as Error).message}`;
  }
}

/** Tasks showing (or not): Upcoming polls with the rest of Home's data only while it does. */
export function setUpcomingWanted(value: boolean): void {
  upcomingWanted = value;
}

/** The Upcoming list, with its revision; a Mac that answers 404 hasn't got it, so the section stays hidden. */
export async function refreshUpcoming(): Promise<void> {
  if (Date.now() < upcomingRetryAt) return;
  const generation = upcomingGeneration;
  try {
    const parsed = parseUpcoming(await api<unknown>(upcomingPath(homeUpcoming.value ? upcomingRevision : null)));
    if (generation !== upcomingGeneration) return;
    homeUpcomingError.value = null;
    upcomingRevision = parsed.revision;
    if (!parsed.unchanged) homeUpcoming.value = parsed.items;
  } catch (error) {
    if (generation !== upcomingGeneration) return;
    if (error instanceof APIError && (error.status === 404 || error.status === 405)) {
      upcomingRetryAt = Date.now() + UPCOMING_RETRY_MS;
      upcomingRevision = null;
      batch(() => {
        homeUpcoming.value = null;
        homeUpcomingError.value = null;
      });
      return;
    }
    homeUpcomingError.value = `Couldn't load Upcoming: ${(error as Error).message}`;
  }
}

/** The list a Cancel or Resume answered with. */
export function applyUpcoming(items: HomeUpcomingItem[], revision: string | null): void {
  upcomingGeneration += 1;
  upcomingRevision = revision;
  batch(() => {
    homeUpcoming.value = items;
    homeUpcomingError.value = null;
  });
}

export async function refreshArtifacts(): Promise<void> {
  try {
    const query = artifactsRevision && homeArtifacts.value ? `?revision=${encodeURIComponent(artifactsRevision)}` : "";
    const data = await api<HomeArtifactsResponse>(`/api/v1/home/artifacts${query}`);
    homeArtifactsError.value = null;
    if ("artifacts" in data) {
      artifactsRevision = data.revision;
      homeArtifacts.value = data;
    }
  } catch (error) {
    homeArtifactsError.value = `Couldn't load artifacts: ${(error as Error).message}`;
  }
}

export async function refreshBackground(): Promise<void> {
  try {
    homeBackground.value = plainMentionsDeep(await api<HomeBackgroundSnapshot>("/api/v1/home/background"));
    homeBackgroundError.value = null;
  } catch (error) {
    homeBackgroundError.value = `Couldn't load background runs: ${(error as Error).message}`;
  }
}

export function needsInput(run: HomeBackgroundSnapshot["runs"][number]): boolean {
  return run.status === "running" && ((run.inputs ?? []).length > 0 || run.activity === "Needs your input");
}

// MARK: Goal-Driven Autonomy (Goals, Decisions, Resource Leases)

export async function refreshGoals(): Promise<void> {
  if (Date.now() < goalsRetryAt) return;
  const generation = goalsGeneration;
  try {
    const rev = homeGoalsSupported.value ? goalsRevision : null;
    const parsed = parseGoalsResponse(await apiHomeGoals(rev), rev);
    if (generation !== goalsGeneration) return;
    goalsRevision = parsed.revision;
    batch(() => {
      homeGoalsSupported.value = true;
      homeGoalsError.value = null;
      if (!parsed.unchanged) homeGoals.value = parsed.goals;
    });
  } catch (error) {
    if (generation !== goalsGeneration) return;
    if (error instanceof APIError && (error.status === 404 || error.status === 405)) {
      goalsRetryAt = Date.now() + UPCOMING_RETRY_MS;
      goalsRevision = null;
      batch(() => {
        homeGoalsSupported.value = false;
        homeGoals.value = [];
        homeGoalsError.value = null;
      });
      return;
    }
    homeGoalsError.value = `Couldn't load goals: ${(error as Error).message}`;
  }
}

export async function refreshDecisions(): Promise<void> {
  if (Date.now() < decisionsRetryAt) return;
  const generation = decisionsGeneration;
  try {
    const rev = homeDecisionsSupported.value ? decisionsRevision : null;
    const parsed = parseDecisionsResponse(await apiHomeDecisions(rev), rev);
    if (generation !== decisionsGeneration) return;
    decisionsRevision = parsed.revision;
    batch(() => {
      homeDecisionsSupported.value = true;
      homeDecisionsError.value = null;
      if (!parsed.unchanged) homeDecisions.value = parsed.decisions;
    });
  } catch (error) {
    if (generation !== decisionsGeneration) return;
    if (error instanceof APIError && (error.status === 404 || error.status === 405)) {
      decisionsRetryAt = Date.now() + UPCOMING_RETRY_MS;
      decisionsRevision = null;
      batch(() => {
        homeDecisionsSupported.value = false;
        homeDecisions.value = [];
        homeDecisionsError.value = null;
      });
      return;
    }
    homeDecisionsError.value = `Couldn't load decisions: ${(error as Error).message}`;
  }
}

export async function refreshLeases(): Promise<void> {
  if (Date.now() < leasesRetryAt) return;
  const generation = leasesGeneration;
  try {
    const rev = homeLeasesSupported.value ? leasesRevision : null;
    const parsed = parseLeasesResponse(await apiHomeLeases(rev), rev);
    if (generation !== leasesGeneration) return;
    leasesRevision = parsed.revision;
    batch(() => {
      homeLeasesSupported.value = true;
      homeLeasesError.value = null;
      if (!parsed.unchanged) {
        homeLeases.value = parsed.leases;
        homeLeaseDefinitions.value = parsed.definitions;
        homeLeaseMemory.value = parsed.memory;
        homeHardwareGates.value = parsed.hardwareGates;
      }
    });
  } catch (error) {
    if (generation !== leasesGeneration) return;
    if (error instanceof APIError && (error.status === 404 || error.status === 405)) {
      leasesRetryAt = Date.now() + UPCOMING_RETRY_MS;
      leasesRevision = null;
      batch(() => {
        homeLeasesSupported.value = false;
        homeLeases.value = [];
        homeLeaseDefinitions.value = [];
        homeLeaseMemory.value = null;
        homeLeasesError.value = null;
      });
      return;
    }
    homeLeasesError.value = `Couldn't load resource leases: ${(error as Error).message}`;
  }
}

async function runGoalLifecycle(id: string, action: "pause" | "resume" | "cancel", reason?: string): Promise<void> {
  homeGoalChangingID.value = id;
  try {
    const parsed = parseGoalsResponse(await mutate(() => apiGoalAction(id, action, reason)), null);
    goalsGeneration += 1;
    goalsRevision = parsed.revision;
    batch(() => {
      homeGoalsSupported.value = true;
      homeGoals.value = parsed.goals;
      homeGoalsError.value = null;
    });
    if (action === "cancel") void refreshLeases();
  } catch (error) {
    homeGoalsError.value = `Couldn't ${action} goal: ${(error as Error).message}`;
    throw error;
  } finally {
    if (homeGoalChangingID.value === id) homeGoalChangingID.value = null;
  }
}

export const pauseGoal = (id: string) => runGoalLifecycle(id, "pause");
export const resumeGoal = (id: string) => runGoalLifecycle(id, "resume");
export const cancelGoal = (id: string) => runGoalLifecycle(id, "cancel");

export async function captureGoalTelemetry(id: string, milestoneID?: string): Promise<void> {
  homeGoalChangingID.value = id;
  try {
    const parsed = parseGoalsResponse(await mutate(() => apiCaptureGoalTelemetry(id, milestoneID)), null);
    goalsGeneration += 1;
    goalsRevision = parsed.revision;
    batch(() => {
      homeGoalsSupported.value = true;
      homeGoals.value = parsed.goals;
      homeGoalsError.value = null;
    });
  } catch (error) {
    homeGoalsError.value = `Couldn't check KPIs: ${(error as Error).message}`;
    throw error;
  } finally {
    if (homeGoalChangingID.value === id) homeGoalChangingID.value = null;
  }
}

export async function resolveDecision(id: string, optionID: string, source = "Cantrip Windows"): Promise<void> {
  homeDecisionResolvingID.value = id;
  try {
    const parsed = parseDecisionsResponse(await mutate(() => apiResolveDecision(id, optionID, source)), null);
    decisionsGeneration += 1;
    decisionsRevision = parsed.revision;
    batch(() => {
      homeDecisionsSupported.value = true;
      homeDecisions.value = parsed.decisions;
      homeDecisionsError.value = null;
    });
    void refreshGoals();
  } catch (error) {
    homeDecisionsError.value = `Couldn't apply choice: ${(error as Error).message}`;
    throw error;
  } finally {
    if (homeDecisionResolvingID.value === id) homeDecisionResolvingID.value = null;
  }
}

export async function releaseLease(id: string): Promise<void> {
  homeLeaseReleasingID.value = id;
  try {
    const parsed = parseLeasesResponse(await mutate(() => apiReleaseLease(id)), null);
    leasesGeneration += 1;
    leasesRevision = parsed.revision;
    batch(() => {
      homeLeasesSupported.value = true;
      homeLeases.value = parsed.leases;
      homeLeaseDefinitions.value = parsed.definitions;
      homeLeaseMemory.value = parsed.memory;
      homeLeasesError.value = null;
    });
  } catch (error) {
    homeLeasesError.value = `Couldn't release lease: ${(error as Error).message}`;
    throw error;
  } finally {
    if (homeLeaseReleasingID.value === id) homeLeaseReleasingID.value = null;
  }
}

// MARK: Mutations (one at a time, never retried: a lost reply may still have reached the Mac)

export async function mutate<T>(work: () => Promise<T>): Promise<T> {
  while (isMutating.value) await new Promise((resolve) => setTimeout(resolve, 50));
  isMutating.value = true;
  try {
    return await work();
  } finally {
    isMutating.value = false;
  }
}

function sessionPath(id: string, action = ""): string {
  return `/api/v1/sessions/${pathComponent(id)}${action ? `/${action}` : ""}`;
}

async function sessionAction(id: string, action: string, body?: unknown): Promise<Detail> {
  const data = await api<SessionResponse>(sessionPath(id, action), { method: "POST", body, recent: true });
  apply(data.session);
  return data.session;
}

export async function sendMessage(id: string, body: SendMessageRequest): Promise<Detail> {
  // Settings › Location: this PC's location for this message only (none for replies and commands).
  const trimmed = body.text.trim();
  if (!body.inputRequestID && !body.location && !trimmed.startsWith("/") && !trimmed.startsWith("!")) {
    const location = await messageLocation();
    if (location) body = { ...body, location };
  }
  if (!body.clientMessageID && typeof crypto !== "undefined" && typeof crypto.randomUUID === "function") {
    body = { ...body, clientMessageID: crypto.randomUUID().toUpperCase() };
  }
  return mutate(() => sessionAction(id, "messages", body)).finally(() => schedule());
}

export async function stop(id: string): Promise<void> {
  stoppingID.value = id;
  try {
    await mutate(() => sessionAction(id, "cancel"));
  } finally {
    if (stoppingID.value === id) stoppingID.value = null;
    schedule();
  }
}

/** Pauses the queue without stopping the currently running turn. */
export async function pauseQueue(id: string): Promise<void> {
  try {
    await mutate(() => sessionAction(id, "pauseQueue"));
  } finally {
    schedule();
  }
}

/** Runs a queue that Stop or Pause held, from its first message. */
export async function resumeQueue(id: string): Promise<void> {
  try {
    await mutate(() => sessionAction(id, "resumeQueue"));
  } finally {
    schedule();
  }
}

/** Sends a steering note to a working tab. Resolves to the host's own words on where it is: in the running turn, or next in the queue. */
export async function steerSession(id: string, message: string): Promise<string | undefined> {
  try {
    return await mutate(async () => {
      const data = await api<SessionResponse & { summary?: string }>(sessionPath(id, "steer"), { method: "POST", body: { message }, recent: true });
      apply(data.session);
      // Up to the Mac's hint for the terminal.
      return data.summary?.split(": `")[0];
    });
  } finally {
    schedule();
  }
}

/** Checkpoints the active turn cleanly and pauses queue advance without discarding WIP. */
export async function cleanPauseSession(id: string, reason?: string): Promise<void> {
  try {
    await mutate(() => sessionAction(id, "pause", reason ? { reason } : undefined));
  } finally {
    schedule();
  }
}

/** Resumes a cleanly paused tab from its checkpoint and unlocks queued work. */
export async function resumePausedSession(id: string): Promise<void> {
  try {
    await mutate(() => sessionAction(id, "resumeTab"));
  } finally {
    schedule();
  }
}

export async function resume(id: string): Promise<void> {
  await mutate(() => sessionAction(id, "resume"));
}

/** Continues a failed run from its error message, with the work it had done (ContinueFailedRun). */
export async function continueFromMessage(id: string, messageID: string): Promise<void> {
  await mutate(() => sessionAction(id, "resume", { messageID }));
}

export async function startFresh(id: string): Promise<void> {
  await mutate(() => sessionAction(id, "start-fresh", {}));
}

/** Deletes a prompt, reply or error with the rest of its exchange on the Mac; ask first (DELETE_MESSAGE_CONFIRMATION). */
export async function deleteMessage(id: string, messageID: string): Promise<void> {
  const body: DeleteMessageRequest = { messageID };
  await mutate(async () => {
    const data = await api<SessionResponse>(sessionPath(id, "delete-message"), { method: "POST", body, recent: true });
    const listed = data.session.deletedMessageIDs ?? [];
    // The deleted message goes from every cached page even if the Mac's list leaves it out.
    apply(isDeleted(messageID, deletedSet(listed)) ? data.session : { ...data.session, deletedMessageIDs: [...listed, messageID] });
  });
}

/** Closes a tab; returns the tab the Mac selects instead. */
export async function closeTab(id: string): Promise<Detail> {
  const replacement = await mutate(() => sessionAction(id, "close"));
  await refresh();
  return replacement;
}

export async function createTab(): Promise<Detail> {
  const data = await mutate(() => api<SessionResponse>("/api/v1/sessions", { method: "POST", recent: true }));
  apply(data.session);
  if (!sessions.value.some((item) => item.id === data.session.id)) sessions.value = [...sessions.value, plainSession(data.session)];
  void refresh();
  return data.session;
}

export async function updateTab(id: string, change: { customTitle?: string; isLocked?: boolean }): Promise<void> {
  await mutate(() => sessionAction(id, "metadata", change));
}

/** Reorders optimistically, then applies the Mac's order (or reverts). */
export async function moveTab(id: string, targetID: string, after: boolean): Promise<void> {
  const before = sessions.value;
  const moving = before.find((item) => item.id === id);
  if (!moving || id === targetID) return;
  const rest = before.filter((item) => item.id !== id);
  const index = rest.findIndex((item) => item.id === targetID);
  if (index < 0) return;
  rest.splice(after ? index + 1 : index, 0, moving);
  sessions.value = rest;
  try {
    const data = await mutate(() => api<MoveTabResponse>(sessionPath(id, "move"), {
      method: "POST", body: { targetID, placement: after ? "after" : "before" },
    }));
    sessions.value = data.sessions.map(plainSession);
    if (data.sections) tabSections.value = data.sections;
  } catch (error) {
    sessions.value = before;
    throw error;
  }
}

function requireSections(): void {
  if (!supportsTabSections.value) throw new Error("Update and reopen Cantrip on your Mac to group its tabs into sections.");
}

/** Adds a section and, with `fileTabID`, files that tab in it. */
export async function createSection(name: string, fileTabID?: string): Promise<void> {
  requireSections();
  const data = await mutate(() => api<TabSectionsResponse>("/api/v1/sections", { method: "POST", body: { name } }));
  tabSections.value = data.sections;
  if (fileTabID && data.section) await fileTab(fileTabID, data.section.id);
  else await refresh();
}

export async function renameSection(id: string, name: string): Promise<void> {
  requireSections();
  const data = await mutate(() => api<TabSectionsResponse>(`/api/v1/sections/${encodeURIComponent(id)}`, { method: "PATCH", body: { name } }));
  tabSections.value = data.sections;
}

/** Moves a section up (-1) or down (1). */
export async function moveSection(id: string, offset: number): Promise<void> {
  const index = tabSections.value.findIndex((section) => section.id === id);
  if (index < 0) return;
  await moveSectionTo(id, index + offset);
}

/** Moves a section to `position`. The new order shows while the Mac saves it and reverts if it fails. */
export async function moveSectionTo(id: string, position: number): Promise<void> {
  requireSections();
  const before = tabSections.value;
  const moved = movedSections(before, id, position);
  if (moved === before) return;
  tabSections.value = moved;
  try {
    const data = await mutate(() => api<TabSectionsResponse>(`/api/v1/sections/${encodeURIComponent(id)}`, {
      method: "PATCH", body: { position },
    }));
    tabSections.value = data.sections;
  } catch (error) {
    if (tabSections.value === moved) tabSections.value = before;
    throw error;
  }
}

/** Deletes a section; its tabs go back to Tabs. */
export async function deleteSection(id: string): Promise<void> {
  requireSections();
  const data = await mutate(() => api<TabSectionsResponse>(`/api/v1/sections/${encodeURIComponent(id)}`, { method: "DELETE" }));
  tabSections.value = data.sections;
  await refresh();
}

/** Files a tab under a section (null: Tabs); the Mac puts it after the section's last tab. */
export async function fileTab(id: string, sectionID: string | null): Promise<void> {
  requireSections();
  await mutate(() => sessionAction(id, "metadata", { sectionID }));
  sessions.value = sessions.value.map((item) => (item.id === id ? { ...item, sectionID: sectionID ?? undefined } : item));
  await refresh();
}

/** Where a tab can run, and why another device can't take it. */
export function tabPlacement(id: string): Promise<TabPlacementResponse> {
  return api<TabPlacementResponse>(sessionPath(id, "placement"));
}

/** Asks the Mac to move an idle tab. It answers at once; the tab's row shows how the move goes. */
export async function moveToDevice(id: string, deviceID: string): Promise<void> {
  await mutate(() => api(sessionPath(id, "placement"), { method: "POST", body: { deviceID } }));
  await refresh();
}

/** A new tab filed under a section. */
export async function createTabInSection(sectionID: string): Promise<Detail> {
  requireSections();
  const data = await mutate(() => api<SessionResponse>("/api/v1/sessions", { method: "POST", body: { sectionID }, recent: true }));
  apply(data.session);
  if (!sessions.value.some((item) => item.id === data.session.id)) sessions.value = [...sessions.value, plainSession(data.session)];
  void refresh();
  return data.session;
}

export async function answerInput(sessionID: string, requestID: string, body: InputAnswerRequest): Promise<void> {
  try {
    await mutate(() => api(sessionPath(sessionID, `input/${pathComponent(requestID)}`), { method: "POST", body }));
  } finally {
    void refresh();
  }
}

export async function cancelSubagent(sessionID: string, agentID: string): Promise<SubagentCancelResponse> {
  try {
    return await api<SubagentCancelResponse>(sessionPath(sessionID, `subagents/${pathComponent(agentID)}/cancel`), { method: "POST" });
  } finally {
    void refresh();
  }
}

export async function removeQueued(sessionID: string, promptID: string): Promise<void> {
  await mutate(async () => {
    const data = await api<SessionResponse>(sessionPath(sessionID, `queue/${pathComponent(promptID)}`), { method: "DELETE", recent: true });
    apply(data.session);
  });
}

export async function sendQueuedNow(sessionID: string, promptID: string): Promise<void> {
  await mutate(() => sessionAction(sessionID, `queue/${pathComponent(promptID)}/send`, {}));
}

export async function editQueued(sessionID: string, promptID: string, text: string, summary?: string): Promise<void> {
  await mutate(async () => {
    const body: Record<string, unknown> = { text };
    if (summary !== undefined) body.summary = summary;
    const data = await api<SessionResponse>(sessionPath(sessionID, `queue/${pathComponent(promptID)}`), {
      method: "PATCH", body, recent: true,
    });
    apply(data.session);
  });
}

export async function mergeQueued(sessionID: string, ids: string[], text?: string, summary?: string): Promise<void> {
  await mutate(async () => {
    const body: Record<string, unknown> = { ids };
    if (text !== undefined) body.text = text;
    if (summary !== undefined) body.summary = summary;
    const data = await api<SessionResponse>(sessionPath(sessionID, "queue/merge"), {
      method: "POST", body, recent: true,
    });
    apply(data.session);
  });
}

export async function reorderQueued(sessionID: string, ids: string[]): Promise<void> {
  await mutate(async () => {
    const data = await api<SessionResponse>(sessionPath(sessionID, "queue/reorder"), {
      method: "POST", body: { ids }, recent: true,
    });
    apply(data.session);
  });
}

/**
 * Runs a queued message in a child tab: its own tab right after the parent (and, in a git
 * repository, its own branch) that merges back when done. The parent stays open. Returns the
 * child's ID.
 */
export async function forkQueued(sessionID: string, promptID: string): Promise<string> {
  const data = await mutate(async () => {
    const response = await api<ForkQueuedResponse>(sessionPath(sessionID, `queue/${pathComponent(promptID)}/fork`), {
      method: "POST", body: {}, recent: true,
    });
    apply(response.session);
    return response;
  });
  await refresh();
  return data.childID;
}

/** One of a child tab card's `actions`, run in its parent. `open` brings back a finished child's tab. */
/** Home's Muse request card: Send (the text shown, or edited; `override` for Send anyway), Edit or Cancel. */
export async function museRequestAction(id: string, action: "send" | "edit" | "cancel",
  body: { text?: string; override?: boolean } = {}): Promise<void> {
  try {
    await mutate(() => api(`/api/v1/muse/requests/${pathComponent(id)}/${action}`, { method: "POST", body }));
  } finally {
    void refresh();
  }
}

export async function actionBrokerApprove(id: string, revision: number, payloadDigest: string, approvalNonce = "", confirmOnMac = false): Promise<void> {
  try {
    await mutate(() => api(`/api/v1/actions/${pathComponent(id)}/approve`, {
      method: "POST",
      body: { revision, payloadDigest, approvalNonce, executor: "Cantrip Gateway Windows", ...(confirmOnMac ? { confirm: "mac" } : {}) },
    }));
  } finally {
    void refresh();
  }
}

export async function actionBrokerEdit(id: string, payload: Record<string, unknown>): Promise<void> {
  try {
    await mutate(() => api(`/api/v1/actions/${pathComponent(id)}/edit`, { method: "POST", body: { payload } }));
  } finally {
    void refresh();
  }
}

export async function actionBrokerCancel(id: string): Promise<void> {
  try {
    await mutate(() => api(`/api/v1/actions/${pathComponent(id)}/cancel`, { method: "POST", body: {} }));
  } finally {
    void refresh();
  }
}

export async function childAction(parentID: string, childID: string, action: ChildTabAction): Promise<void> {
  try {
    await mutate(() => sessionAction(parentID, `children/${pathComponent(childID)}/${pathComponent(action)}`, {}));
  } finally {
    await refresh();
  }
}

export function childConversation(parentID: string, childID: string) {
  return fetchChildConversation(parentID, childID);
}

export async function stopBackgroundRun(runID: string): Promise<void> {
  homeBackground.value = plainMentionsDeep(await api<HomeBackgroundSnapshot>(`/api/v1/home/background/${pathComponent(runID)}/stop`, { method: "POST" }));
  void refresh();
}

/** Forgets cached state when the app pairs with a different Mac. */
export function reset(): void {
  privateMascotLoader.reset();
  resetHostMascot();
  resetAgentsAndSpaces();
  resetApprovals();
  clearRevalidatedReads();
  batch(() => {
    sessions.value = [];
    tabSections.value = [];
    supportsTabSections.value = false;
    clusterDevices.value = [];
    homeSummary.value = null;
    homeInputs.value = [];
    details.value = new Map();
    selectedID.value = null;
    homeTasks.value = null;
    homeLiveCards.value = null;
    homeArtifacts.value = null;
    homeViews.value = null;
    homeViewsError.value = null;
    homeUpcoming.value = null;
    homeUpcomingError.value = null;
    homeBackground.value = null;
    homeGoals.value = [];
    homeGoalsSupported.value = false;
    homeGoalsError.value = null;
    homeDecisions.value = [];
    homeDecisionsSupported.value = false;
    homeDecisionsError.value = null;
    homeLeases.value = [];
    homeLeaseDefinitions.value = [];
    homeLeaseMemory.value = null;
    homeLeasesSupported.value = false;
    homeLeasesError.value = null;
    listed.value = false;
    agentWindowCount.value = 0;
  });
  expanded.clear();
  resetThreads();
  tasksRevision = null;
  artifactsRevision = null;
  viewsRevision = null;
  upcomingRevision = null;
  goalsRevision = null;
  decisionsRevision = null;
  leasesRevision = null;
  upcomingRetryAt = 0;
  goalsRetryAt = 0;
  decisionsRetryAt = 0;
  leasesRetryAt = 0;
  upcomingGeneration += 1;
  goalsGeneration += 1;
  decisionsGeneration += 1;
  leasesGeneration += 1;
  reportedSettings = "";
}
