// Window navigation (MacHomeNavigation.swift): Home's sections, the open project tab, and sheets.
import { batch, effect, signal } from "@preact/signals";
import type { DeliveryMode, RemoteHandoffResult, RemoteSessionSummary } from "../api/types";
import { toast } from "../ui/kit";
import { closeBackgroundLog, openBackgroundLog, shownSessionID } from "./backgroundLog";
import { agents, agentSessions, loadAgentDetail } from "./agentsAndSpaces";
import { approvalFocus, setApprovalsShown } from "./approvals";
import * as remote from "./remote";

export type Section = "chat" | "tasks" | "spaces" | "artifacts";

export const SECTIONS: { id: Section; title: string; icon: "bubble.left.and.bubble.right" | "checklist" | "sparkles" | "square.grid.2x2" }[] = [
  { id: "chat", title: "Chat", icon: "bubble.left.and.bubble.right" },
  { id: "tasks", title: "Tasks", icon: "checklist" },
  { id: "spaces", title: "Spaces", icon: "sparkles" },
  { id: "artifacts", title: "Artifacts", icon: "square.grid.2x2" },
];

export type InspectorSegment = "activity" | "live" | "terminal";
export type AgentInspectorSegment = "live" | "activity" | "profile" | "spaces" | "comms";

export type SheetState =
  | { kind: "background"; focusSessionID?: string }
  | { kind: "rename"; sessionID: string }
  /** A section's name: a new one (filing `fileTabID` in it) or a rename of `sectionID`. */
  | { kind: "sectionName"; sectionID?: string; fileTabID?: string }
  | { kind: "tabDevice"; sessionID: string }
  | { kind: "modelSettings"; sessionID: string }
  | { kind: "inputRequests"; sessionID: string }
  | { kind: "macAccess" }
  | { kind: "agentWindows" }
  | { kind: "mcpServers"; tabID?: string }
  | { kind: "skills" }
  | { kind: "usage" }
  | { kind: "efficiency" }
  | { kind: "memory" }
  | { kind: "builds" }
  | { kind: "mascot" }
  | { kind: "maintenance" }
  | { kind: "voiceMode" }
  | { kind: "queue"; sessionID: string }
  | { kind: "backgroundTasks"; sessionID: string }
  | { kind: "promptReader"; title: string; text: string }
  | { kind: "agentOutput"; result: RemoteHandoffResult }
  | { kind: "agentCreator" }
  | { kind: "agentEditor"; agentID: string }
  | { kind: "ruleLibrary" };

function persisted<T>(key: string, initial: T) {
  let value = initial;
  try {
    const raw = localStorage.getItem(key);
    if (raw !== null) value = JSON.parse(raw) as T;
  } catch { /* first launch */ }
  const state = signal<T>(value);
  effect(() => {
    try { localStorage.setItem(key, JSON.stringify(state.value)); } catch { /* storage full */ }
  });
  // The Settings window shares this storage (Pause Agent is a switch there): follow its changes.
  addEventListener("storage", (event) => {
    if (event.key !== key || event.newValue === null) return;
    try { state.value = JSON.parse(event.newValue) as T; } catch { /* not ours */ }
  });
  return state;
}

export const section = signal<Section>("chat");
/** The project tab shown in the detail pane; null shows Home's section. */
export const openTabID = signal<string | null>(null);
/** Currently selected Specialist Agent ID (opens its dedicated chat session + Agent Inspector). */
export const openAgentID = signal<string | null>(null);
/** Full-pane Interactive Space ID shown in the detail column; null shows normal Chat/Tasks/Artifacts/Tab. */
export const openSpaceID = signal<string | null>(null);
/** Home's background log (Background › Full Log), shown read-only in the detail pane; never a tab, as the Mac never lists it. */
export const logID = signal<string | null>(null);
export const sheet = signal<SheetState | null>(null);
export const sidebarHidden = persisted("gateway.sidebarHidden", false);
/** Right-hand 3rd column Inspector pane (Live | Spaces | Terminal or Agent Profile | Spaces | Comms). */
export const inspectorOpen = persisted("gateway.inspectorOpen", true);
export const inspectorSegment = signal<InspectorSegment>("live");
export const agentInspectorSegment = signal<AgentInspectorSegment>("profile");
export const inspectorSpaceID = signal<string | null>(null);
export const inspectedActivityMessageID = signal<string | null>(null);

export function openActivityInspector(messageID?: string): void {
  batch(() => {
    if (messageID) inspectedActivityMessageID.value = messageID;
    if (openAgentID.value) agentInspectorSegment.value = "activity";
    else inspectorSegment.value = "activity";
    inspectorOpen.value = true;
  });
}

/** Shows the approvals in the Inspector's Live pane, at `id`'s card when given. */
export function openApproval(id: string | null): void {
  closeAll();
  batch(() => {
    if (openAgentID.value) agentInspectorSegment.value = "live";
    else inspectorSegment.value = "live";
    inspectorOpen.value = true;
    approvalFocus.value = id;
  });
  remote.refreshNow();
}

export function openReasoningInspector(messageID?: string): void {
  openActivityInspector(messageID);
}
/** Inline sidebar tab search state. */
export const tabSearchOpen = signal(false);
export const tabSearchQuery = signal("");
/** The open tab's terminal pane under its conversation (Ctrl+`). */
export const terminalOpen = persisted("gateway.terminalOpen", false);
export const terminalHeight = persisted("gateway.terminalHeight", 240);
/** Same key as the Mac app ("hermes.paused"): no requests are sent while paused. */
export const paused = persisted("hermes.paused", false);
/** How the next message reaches a working tab; back to Auto after each send (like the Mac). */
export const deliveryMode = signal<DeliveryMode>("auto");
/** Text to put in the composer when Chat opens (Tasks/Artifacts "+"). */
export const composerPrefill = signal<string | null>(null);
/** Bumped to move keyboard focus into the composer. */
export const composerFocusRequest = signal(0);
/** The question a chat reply answers, when the user picked one (else the first). */
export const chosenQuestion = signal<{ sessionID: string; requestID: string } | null>(null);

// The chat shows the background log, an open Specialist Agent's chat, or the open tab, else Home.
effect(() => {
  const agentID = openAgentID.value;
  let target: string | null = null;
  if (logID.value) {
    target = logID.value;
  } else if (agentID) {
    const agent = agents.value.find((a) => a.id === agentID);
    target = agent?.sessionID ?? agentSessions.value[agentID]?.id ?? null;
  } else {
    target = shownSessionID(null, openTabID.value, remote.homeID.value ?? null);
  }
  remote.setHomeDataWanted((openTabID.value === null && openAgentID.value === null && logID.value === null) || inspectorOpen.value);
  remote.setInspectorWanted(inspectorOpen.value);
  setApprovalsShown(inspectorOpen.value);
  remote.select(target);
});

// A tab closed elsewhere (the Mac, another device) returns to Home. Only a list requested after
// the tab opened counts, so a list already in flight can't close a tab that was just created.
let openedTab: string | null = null;
let openedAt = 0;
effect(() => {
  const id = openTabID.value;
  if (id !== openedTab) {
    openedTab = id;
    openedAt = Date.now();
  }
  if (id && remote.listed.value && remote.listedAt.value > openedAt && !remote.sessions.value.some((item) => item.id === id)) {
    openTabID.value = null;
    deliveryMode.value = "auto";
  }
});

export function closeAll(): void {
  sheet.value = null;
}

export function openTab(id: string): void {
  closeAll();
  logID.value = null;
  openAgentID.value = null;
  openSpaceID.value = null;
  if (openTabID.value !== id) deliveryMode.value = "auto";
  openTabID.value = id;
  composerFocusRequest.value++;
}

export function openAgent(agentID: string): void {
  closeAll();
  logID.value = null;
  openTabID.value = null;
  openSpaceID.value = null;
  if (openAgentID.value !== agentID) deliveryMode.value = "auto";
  openAgentID.value = agentID;
  composerFocusRequest.value++;
  void loadAgentDetail(agentID);
}

export function openSpace(spaceID: string): void {
  closeAll();
  logID.value = null;
  openSpaceID.value = spaceID;
  inspectorSpaceID.value = spaceID;
}

export function closeSpace(): void {
  openSpaceID.value = null;
}

export function toggleInspector(): void {
  inspectorOpen.value = !inspectorOpen.value;
}

export function showHome(target?: Section): void {
  if (target) section.value = target;
  logID.value = null;
  openSpaceID.value = null;
  if (openTabID.value !== null || openAgentID.value !== null) {
    openTabID.value = null;
    openAgentID.value = null;
    deliveryMode.value = "auto";
  }
}

export function openChat(prefill?: string): void {
  showHome("chat");
  if (prefill !== undefined) composerPrefill.value = prefill;
  composerFocusRequest.value++;
}

export function showBackground(focusSessionID?: string): void {
  showHome();
  sheet.value = { kind: "background", focusSessionID };
}

/** Whether the log's transcript shows a focus ring when it takes focus: only when Full Log was pressed from the keyboard. */
export const logFocus = { visible: false };

/** Background › Full Log: the background runs' reports, from the Mac's background log session. */
export function openFullLog(fromKeyboard = false): boolean {
  logFocus.visible = fromKeyboard;
  return batch(() => openBackgroundLog({ sheet, openTabID, logID }, remote.homeBackground.peek()));
}

/** Back from the log: to the Background sheet it came from, or to Home. */
export function closeFullLog(toBackground = true): void {
  batch(() => closeBackgroundLog({ sheet, openTabID, logID }, toBackground));
}

export async function createTab(): Promise<void> {
  if (remote.isMutating.value || !remote.listed.value) return;
  try {
    const session = await remote.createTab();
    openTab(session.id);
  } catch (error) {
    toast(`Couldn't open a new tab: ${(error as Error).message}`);
  }
}

/** Closes a tab; closing the open one returns to Home. */
export async function closeTab(id: string): Promise<void> {
  const wasOpen = openTabID.value === id;
  try {
    await remote.closeTab(id);
    if (wasOpen && openTabID.value === id) showHome();
  } catch (error) {
    toast(`Couldn't close the tab: ${(error as Error).message}`);
  }
}

export function openModelSettings(session: RemoteSessionSummary | null | undefined): void {
  if (!session) return;
  sheet.value = { kind: "modelSettings", sessionID: session.id };
}
