// Every action card waiting for approval on the Mac, from Home and every tab, for the Inspector's
// Live pane (CantripRemoteModel+Approvals.swift). The Mac's list never carries a card's one-time
// approval value; approving goes through the card itself, as in the transcript.
import { computed, signal } from "@preact/signals";
import { api, pathComponent } from "../api/client";
import type { OpenActionsResponse, RemoteActionCard, WaitingPrompt } from "../api/types";
import { bridge } from "../bridge";

export const openApprovals = signal<RemoteActionCard[]>([]);
/** Everything else that waits for the user, in the Mac's order; empty from an older Mac. */
export const openPrompts = signal<WaitingPrompt[]>([]);
/** Cards answered while the pane shows them, so a card doesn't vanish under the pointer. */
const receipts = signal<RemoteActionCard[]>([]);
/** The card asked for (a notification, a child tab), to scroll to. */
export const approvalFocus = signal<string | null>(null);

const raisedAt = (card: RemoteActionCard): number => card.createdAt ?? card.updatedAt;

/** What Live shows, newest first: the open cards, and those answered since the pane opened. */
export const shownApprovals = computed(() => {
  const open = new Set(openApprovals.value.map((card) => card.id));
  return [...openApprovals.value, ...receipts.value.filter((card) => !open.has(card.id))].sort((a, b) => raisedAt(b) - raisedAt(a));
});

const PROMPT_TYPES = new Set<string>(["input", "child", "muse", "handoff"] satisfies WaitingPrompt["type"][]);
let revision: string | null = null;
let generation = 0;
let paneShown = false;

/**
 * Reads the list when the Mac's revision of it moved, whether or not the pane is open: the button
 * that opens the pane shows the count. An older Mac sends no revision and lists nothing. A failed
 * read keeps the old revision, so the next poll tries again.
 */
export async function refreshApprovals(listed: string | null | undefined): Promise<void> {
  if (!listed) {
    if (openApprovals.value.length) openApprovals.value = [];
    if (openPrompts.value.length) openPrompts.value = [];
    revision = null;
    return;
  }
  const asked = approvalFocus.value;
  if (listed === revision && (!asked || shownApprovals.value.some((card) => card.id === asked))) return;
  const started = generation, first = revision === null;
  let list: OpenActionsResponse;
  try {
    list = await api<OpenActionsResponse>("/api/v1/actions/open");
  } catch {
    return;
  }
  if (started !== generation) return;
  const previous = openApprovals.value.map((card) => card.id), open = new Set(list.actions.map((card) => card.id));
  openApprovals.value = list.actions;
  // A kind this build can't draw is left out; its tab still shows it.
  openPrompts.value = (list.prompts ?? []).filter((prompt) => PROMPT_TYPES.has(prompt.type) && (prompt as unknown as Record<string, unknown>)[prompt.type]);
  revision = list.revision;
  if (!first) for (const card of list.actions) if (!previous.includes(card.id)) notify(card);
  const kept = receipts.value.filter((card) => !open.has(card.id));
  const answered = paneShown ? previous.filter((id) => !open.has(id)) : [];
  const focus = approvalFocus.value;
  if (focus && !open.has(focus) && !answered.includes(focus)) answered.push(focus);
  for (const id of answered) {
    if (kept.some((card) => card.id === id)) continue;
    try {
      const card = (await api<{ action: RemoteActionCard }>(`/api/v1/actions/${pathComponent(id)}`)).action;
      if (started !== generation) return;
      kept.push(card);
    } catch {
      // Gone from the Mac: nothing to show, or to ask for again at every poll.
      if (approvalFocus.value === id) approvalFocus.value = null;
    }
  }
  receipts.value = kept;
}

function notify(card: RemoteActionCard): void {
  bridge.notifyApproval?.({ id: card.id, title: "Waiting for your approval", body: card.headline });
}

/** The pane opened or closed. Closed, answered cards are done with. */
export function setApprovalsShown(shown: boolean): void {
  paneShown = shown;
  if (shown) return;
  receipts.value = [];
  approvalFocus.value = null;
}

/** A child tab waiting for its repository's merge checks: that card, else the newest such card. */
export function approvalForRepository(name: string | undefined): string | null {
  const checks = openApprovals.value.filter((card) => card.kind === "gates_trust");
  return (checks.find((card) => card.targetSummary === name) ?? checks[0])?.id ?? null;
}

/** Another Mac was picked. */
export function resetApprovals(): void {
  generation++;
  revision = null;
  openApprovals.value = [];
  openPrompts.value = [];
  receipts.value = [];
  approvalFocus.value = null;
}
