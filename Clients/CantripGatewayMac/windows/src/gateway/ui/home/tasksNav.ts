// Tasks' in-pane navigation (the Mac pushes a workspace and its records, or a view, in a NavigationStack), its
// sheets, and where keyboard focus and scrolling return when going back.
import { signal } from "@preact/signals";
import type { HomeTask, HomeTaskRecord } from "../../api/types";

export type TasksRoute =
  | { kind: "list" }
  | { kind: "workspace"; taskID: string }
  /** `fromView`: opened by a view's button, so Back returns to that view. */
  | { kind: "record"; taskID: string; recordID: string; fromView?: string }
  | { kind: "view"; viewID: string };

export const route = signal<TasksRoute>({ kind: "list" });
/** The open workspace's search text (kept while a record is open, cleared when another workspace opens). */
export const search = signal("");
/** The task whose Edit Task sheet is open (a snapshot from when it opened). */
export const editingTask = signal<HomeTask | null>(null);
/** The record editor: a new record (null) or a snapshot of the one being edited. */
export const recordEditor = signal<{ taskID: string; record: HomeTaskRecord | null } | null>(null);

/** data-focus-key of the element to focus after the next render (the row a Back returns to). */
let pendingFocus: string | null = null;
const scrolls = new Map<string, number>();

export function openWorkspace(taskID: string): void {
  if (route.value.kind === "list") search.value = "";
  scrolls.delete(`workspace:${taskID}`);
  route.value = { kind: "workspace", taskID };
}

export function openRecord(taskID: string, recordID: string, fromView?: string): void {
  scrolls.delete(`record:${taskID}:${recordID}`);
  route.value = fromView ? { kind: "record", taskID, recordID, fromView } : { kind: "record", taskID, recordID };
}

export function openView(viewID: string): void {
  scrolls.delete(`view:${viewID}`);
  route.value = { kind: "view", viewID };
}

export function back(): void {
  const current = route.value;
  if (current.kind === "record" && current.fromView) {
    route.value = { kind: "view", viewID: current.fromView };
  } else if (current.kind === "view") {
    pendingFocus = `view:${current.viewID}`;
    route.value = { kind: "list" };
  } else if (current.kind === "record") {
    pendingFocus = `record:${current.recordID}`;
    route.value = { kind: "workspace", taskID: current.taskID };
  } else if (current.kind === "workspace") {
    pendingFocus = `task:${current.taskID}`;
    search.value = "";
    route.value = { kind: "list" };
  }
}

/** Focuses the row Back returned to, once it has rendered. */
export function restoreFocus(container: HTMLElement | null): void {
  if (!pendingFocus || !container) return;
  const target = container.querySelector<HTMLElement>(`[data-focus-key="${CSS.escape(pendingFocus)}"]`);
  pendingFocus = null;
  target?.focus();
}

export function savedScroll(key: string): number {
  return scrolls.get(key) ?? 0;
}

export function saveScroll(key: string, top: number): void {
  scrolls.set(key, top);
}

// MARK: Collapsible sections (the views grid spec): remembered on this PC

export type TasksSection = "views" | "upcoming" | "goals" | "leases" | "tasks";

/** localStorage keys: "1" collapsed, absent or "0" expanded. */
export const SECTION_COLLAPSED_KEYS: Readonly<Record<TasksSection, string>> = {
  views: "cantrip.home.views.collapsed",
  upcoming: "cantrip.home.upcoming.collapsed",
  goals: "cantrip.home.goals.collapsed",
  leases: "cantrip.home.leases.collapsed",
  tasks: "cantrip.home.tasks.collapsed",
};

type FlagStorage = Pick<Storage, "getItem" | "setItem">;

function storage(): FlagStorage | null {
  try { return globalThis.localStorage ?? null; } catch { return null; }
}

/** Bumped by every change so sections redraw; the flags themselves live in storage. */
const collapseChanges = signal(0);

export function sectionCollapsed(section: TasksSection, store: FlagStorage | null = storage()): boolean {
  void collapseChanges.value;
  try { return store?.getItem(SECTION_COLLAPSED_KEYS[section]) === "1"; } catch { return false; }
}

export function setSectionCollapsed(section: TasksSection, collapsed: boolean, store: FlagStorage | null = storage()): void {
  try { store?.setItem(SECTION_COLLAPSED_KEYS[section], collapsed ? "1" : "0"); } catch { /* storage unavailable */ }
  collapseChanges.value += 1;
}

export function toggleSection(section: TasksSection, store: FlagStorage | null = storage()): void {
  setSectionCollapsed(section, !sectionCollapsed(section, store), store);
}
