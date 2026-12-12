// Queued messages (CantripQueueView.swift): summary-first composer bar and Queue management sheet
// with status banner, Pause/Resume, Select/Merge mode, drag/keyboard Reorder, and expandable cards.
import "./activity.css";
import type { JSX } from "preact";
import { useEffect, useState } from "preact/hooks";
import { api, pathComponent } from "../../api/client";
import type { QueuedPrompt, RemoteSessionDetail, RemoteSessionSummary, SessionUpdateResponse } from "../../api/types";
import * as remote from "../../state/remote";
import { Icon } from "../icons";
import { alertDialog, confirmDialog, openMenu, Sheet, Spinner, type MenuEntry } from "../kit";
import { MacImage } from "../transcript/Message";
import {
  isQueueItemForkEligible,
  movedToEdge,
  orderedMergeIDs,
  promptPages,
  queueBanner,
  queueItemPills,
  queueItemSummary,
} from "./activityLogic";
import { DisconnectedNotice } from "./BackgroundTasksSheet";

const REMOVAL_UNSUPPORTED = "Update and reopen Cantrip on your Mac to remove queued messages from Cantrip Agent.";
const SEND_NOW_UNSUPPORTED = "Update and reopen Cantrip on your Mac to send queued messages now from Cantrip Agent. The message is still queued.";
const CHILD_TABS_UNSUPPORTED = "Update and reopen Cantrip on your Mac to run queued messages in child tabs. The message is still queued.";
const QUEUE_MGMT_UNSUPPORTED = "Update and reopen Cantrip on your Mac to edit, merge, or reorder queued messages.";

function queuedPrompts(session: RemoteSessionSummary): QueuedPrompt[] | undefined {
  return (session as Partial<RemoteSessionDetail>).queued ?? remote.details.value.get(session.id)?.queued;
}

/** Clean summary-first composer queue bar, with Resume when paused. */
export function QueueButton(props: { session: RemoteSessionSummary; onOpen: () => void }): JSX.Element | null {
  const { session } = props;
  if (session.queuedCount <= 0) return null;
  const next = queuedPrompts(session)?.[0];
  const nextSummary = next ? queueItemSummary(next) : null;
  const paused = session.queuePaused === true;
  const badge = paused ? null
    : session.queueHeldByFailedRun ? { text: "Stopped", tone: "danger" }
    : session.childMergeHold ? { text: "Merging", tone: "info" }
    : (session.activeWaitCount ?? 0) > 0 || (session.activeWaits?.length ?? 0) > 0 ? { text: "Waiting", tone: "waiting" }
    : session.queueHoldReason ? { text: "Waiting", tone: "warning" }
    : session.isStreaming ? { text: "Running", tone: "accent" }
    : null;
  const icon = paused ? "pause.circle"
    : session.queueHeldByFailedRun ? "exclamationmark.triangle"
    : (session.activeWaitCount ?? 0) > 0 || (session.activeWaits?.length ?? 0) > 0 ? "hourglass"
    : session.childMergeHold ? "arrow.triangle.branch"
    : "clock";
  const open = (
    <button type="button" class="act-queue-button" onClick={props.onOpen} title="View messages waiting to run on your Mac">
      <span class="act-queue-head">
        <Icon name={icon} size={12} class={badge?.tone === "waiting" ? "waiting" : undefined} />
        <span>{paused ? `Queue paused (${session.queuedCount})` : `${session.queuedCount} queued`}</span>
        {badge ? <span class={`act-queue-state ${badge.tone}`}>· {badge.text}</span> : null}
        <span class="grow" />
        <Icon name="chevron.right" size={12} class="act-chevron" />
      </span>
      {nextSummary ? <span class="act-queue-preview">{nextSummary.title}</span> : null}
    </button>
  );
  if (!paused) return open;
  return (
    <div class="sh-buttons">
      {open}
      <button type="button" class="btn" aria-label="Resume the queue" title="Run the queued messages again, from the first one"
        disabled={remote.isMutating.value} onClick={() => void remote.resumeQueue(session.id)}>Resume</button>
    </div>
  );
}

/** The Mac's prepare step: re-read the tab (cheaply, by revision) and check it still supports the action. */
async function requireCapability(
  sessionID: string,
  key: "supportsQueueRemoval" | "supportsQueueSendNow" | "supportsChildTabs" | "supportsQueueEdit" | "supportsQueueMerge" | "supportsQueueReorder",
  message: string,
): Promise<void> {
  const cached = remote.details.peek().get(sessionID);
  const query = cached?.historyRevision ? `?revision=${encodeURIComponent(cached.historyRevision)}` : "";
  const data = await api<SessionUpdateResponse>(`/api/v1/sessions/${pathComponent(sessionID)}${query}`, { recent: true });
  let host: RemoteSessionSummary | undefined = cached;
  if ("session" in data) {
    remote.apply(data.session);
    host = data.session;
  }
  if (host?.[key] !== true) throw new Error(message);
}

/** Paged view of a long prompt (PromptReader in PromptTextView.swift). */
function PromptReader(props: { text: string; onClose: () => void }): JSX.Element {
  const pages = promptPages(props.text);
  const [page, setPage] = useState(0);
  return (
    <Sheet title="Full prompt" onClose={props.onClose} width={600} height={560}
      actions={<button type="button" class="btn small" onClick={() => void navigator.clipboard.writeText(props.text)}>Copy all</button>}
      footer={<>
        <button type="button" class="btn" disabled={page === 0} onClick={() => setPage(page - 1)}>Previous</button>
        <span class="spacer" />
        <span class="caption" aria-live="polite">Page {page + 1}</span>
        <span class="spacer" />
        <button type="button" class="btn" disabled={page >= pages.length - 1} onClick={() => setPage(page + 1)}>Next</button>
        <button type="button" class="btn primary" onClick={props.onClose}>Done</button>
      </>}>
      <div class="act-reader-text selectable" key={page}>{pages[page]}</div>
    </Sheet>
  );
}

type QueueMode = "browse" | "selecting" | "reordering";

export function QueueSheet(props: { sessionID: string; onClose: () => void }): JSX.Element {
  const { sessionID } = props;
  const [mode, setMode] = useState<QueueMode>("browse");
  const [expandedIDs, setExpandedIDs] = useState<Set<string>>(() => new Set());
  const [selectedIDs, setSelectedIDs] = useState<Set<string>>(() => new Set());
  const [pendingOrder, setPendingOrder] = useState<string[] | null>(null);
  const [dragID, setDragID] = useState<string | null>(null);
  const [dragOverID, setDragOverID] = useState<string | null>(null);
  const [showWaits, setShowWaits] = useState(false);
  const [busyRowID, setBusyRowID] = useState<string | null>(null);
  const [reading, setReading] = useState<string | null>(null);
  const [editing, setEditing] = useState<{ prompt: QueuedPrompt; draft: string } | null>(null);
  const [busyOp, setBusyOp] = useState(false);

  const detail = remote.details.value.get(sessionID);
  const summary = sessionID === remote.homeID.value ? remote.homeSummary.value : remote.sessions.value.find((item) => item.id === sessionID);
  const session: RemoteSessionSummary | undefined = detail ?? summary ?? undefined;
  const rawQueue = detail?.queued ?? [];
  const rawIDsKey = rawQueue.map((item) => item.id).join(",");

  useEffect(() => {
    const live = new Set(rawQueue.map((item) => item.id));
    setExpandedIDs((prev) => {
      const next = new Set([...prev].filter((id) => live.has(id)));
      return next.size === prev.size ? prev : next;
    });
    setSelectedIDs((prev) => {
      const next = new Set([...prev].filter((id) => live.has(id)));
      return next.size === prev.size ? prev : next;
    });
    if (pendingOrder && pendingOrder.join(",") === rawIDsKey) {
      setPendingOrder(null);
    }
    if (rawQueue.length < 2 && mode !== "browse") {
      setMode("browse");
      setSelectedIDs(new Set());
    }
  }, [rawIDsKey]);

  const queued: QueuedPrompt[] = (() => {
    if (!pendingOrder?.length) return rawQueue;
    const byID = new Map(rawQueue.map((item) => [item.id, item]));
    const seen = new Set<string>();
    const ordered: QueuedPrompt[] = [];
    for (const id of pendingOrder) {
      const item = byID.get(id);
      if (item && !seen.has(id)) { seen.add(id); ordered.push(item); }
    }
    for (const item of rawQueue) {
      if (!seen.has(item.id)) { seen.add(item.id); ordered.push(item); }
    }
    return ordered;
  })();

  const supportsSendNow = session?.supportsQueueSendNow === true;
  const supportsRemoval = session?.supportsQueueRemoval === true;
  const supportsEdit = session?.supportsQueueEdit === true;
  const supportsMerge = session?.supportsQueueMerge === true;
  const supportsReorder = session?.supportsQueueReorder === true;
  const supportsChildTabs = session?.supportsChildTabs === true;
  const childTabsUnavailable = supportsChildTabs ? session?.childTabsUnavailableReason || null : null;
  const canMutate = remote.isConnected.value && !remote.isMutating.value && busyRowID === null && !busyOp;
  const canRemove = canMutate && supportsRemoval;
  const canSendNow = canMutate && supportsSendNow;
  const canEdit = canMutate && supportsEdit;
  const canMerge = canMutate && supportsMerge;
  const canReorder = canMutate && supportsReorder;

  const remove = async (prompt: QueuedPrompt, title: string) => {
    if (remote.isMutating.peek()) {
      void alertDialog("Could not remove message", "Wait for the current request to finish, then try removing the message again.");
      return;
    }
    const confirmed = await confirmDialog({
      title: `Remove “${title}”?`,
      message: "This removes the queued prompt without stopping the current task.",
      confirm: "Remove",
      destructive: true,
    });
    if (!confirmed) return;
    setBusyRowID(prompt.id);
    try {
      await requireCapability(sessionID, "supportsQueueRemoval", REMOVAL_UNSUPPORTED);
      await remote.removeQueued(sessionID, prompt.id);
    } catch (error) {
      void alertDialog("Could not remove message",
        (error as Error).message || "Removal could not be confirmed. Check the queue before trying again.");
    } finally {
      setBusyRowID(null);
    }
  };

  const sendNow = async (prompt: QueuedPrompt) => {
    if (remote.isMutating.peek()) {
      void alertDialog("Could not send message", "Wait for the current request to finish, then try sending the message again.");
      return;
    }
    setBusyRowID(prompt.id);
    let sent = false;
    try {
      await requireCapability(sessionID, "supportsQueueSendNow", SEND_NOW_UNSUPPORTED);
      await remote.sendQueuedNow(sessionID, prompt.id);
      sent = true;
    } catch (error) {
      void alertDialog("Could not send message",
        (error as Error).message || "Sending could not be confirmed. Check the conversation before trying again.");
    } finally {
      setBusyRowID(null);
    }
    if (sent && (remote.details.peek().get(sessionID)?.queuedCount ?? 0) === 0) props.onClose();
  };

  const fork = async (prompt: QueuedPrompt) => {
    if (remote.isMutating.peek()) {
      void alertDialog("Could not start a child tab", "Wait for the current request to finish, then try again.");
      return;
    }
    setBusyRowID(prompt.id);
    let forked = false;
    try {
      await requireCapability(sessionID, "supportsChildTabs", CHILD_TABS_UNSUPPORTED);
      await remote.forkQueued(sessionID, prompt.id);
      forked = true;
    } catch (error) {
      void alertDialog("Could not start a child tab",
        (error as Error).message || "The child tab could not be confirmed. Check the tab list before trying again.");
    } finally {
      setBusyRowID(null);
    }
    if (forked && (remote.details.peek().get(sessionID)?.queuedCount ?? 0) === 0) props.onClose();
  };

  const saveEdit = async () => {
    if (!editing) return;
    const trimmedText = editing.draft.trim();
    if (!trimmedText) return;
    setBusyOp(true);
    try {
      await requireCapability(sessionID, "supportsQueueEdit", QUEUE_MGMT_UNSUPPORTED);
      await remote.editQueued(sessionID, editing.prompt.id, trimmedText);
      setEditing(null);
    } catch (error) {
      void alertDialog("Could not edit queued prompt", (error as Error).message || "The edit could not be saved.");
    } finally {
      setBusyOp(false);
    }
  };

  const commitOrder = async (nextIDs: string[]) => {
    if (nextIDs.join(",") === queued.map((item) => item.id).join(",")) return;
    setPendingOrder(nextIDs);
    setBusyOp(true);
    try {
      await requireCapability(sessionID, "supportsQueueReorder", QUEUE_MGMT_UNSUPPORTED);
      await remote.reorderQueued(sessionID, nextIDs);
    } catch (error) {
      setPendingOrder(null);
      void alertDialog("Could not reorder queue", (error as Error).message || "The queue order could not be saved.");
    } finally {
      setBusyOp(false);
    }
  };

  const move = (prompt: QueuedPrompt, delta: number) => {
    const index = queued.findIndex((item) => item.id === prompt.id);
    const target = index + delta;
    if (index < 0 || target < 0 || target >= queued.length) return;
    const next = queued.map((item) => item.id);
    const [moved] = next.splice(index, 1);
    next.splice(target, 0, moved);
    void commitOrder(next);
  };

  const toggleSelect = (id: string) => {
    setSelectedIDs((prev) => {
      const next = new Set(prev);
      if (next.has(id)) next.delete(id);
      else next.add(id);
      return next;
    });
  };

  const toggleExpand = (id: string) => {
    setExpandedIDs((prev) => {
      const next = new Set(prev);
      if (next.has(id)) next.delete(id);
      else next.add(id);
      return next;
    });
  };

  const mergeSelected = async () => {
    const ids = orderedMergeIDs(selectedIDs, queued);
    if (ids.length < 2) return;
    setBusyOp(true);
    try {
      await requireCapability(sessionID, "supportsQueueMerge", QUEUE_MGMT_UNSUPPORTED);
      await remote.mergeQueued(sessionID, ids);
      setSelectedIDs(new Set());
      setMode("browse");
    } catch (error) {
      void alertDialog("Could not merge queued items", (error as Error).message || "The items could not be merged.");
    } finally {
      setBusyOp(false);
    }
  };

  const togglePause = async (action: "pause" | "resume") => {
    setBusyOp(true);
    try {
      if (action === "resume") await remote.resumeQueue(sessionID);
      else await remote.pauseQueue(sessionID);
    } catch (error) {
      void alertDialog(
        action === "pause" ? "Could not pause queue" : "Could not resume queue",
        (error as Error).message || "Please try again.",
      );
    } finally {
      setBusyOp(false);
    }
  };

  const openRowMenu = (event: MouseEvent, prompt: QueuedPrompt, index: number, itemSummary: ReturnType<typeof queueItemSummary>, forkEligible: boolean) => {
    const entries: MenuEntry[] = [];
    if (supportsSendNow) entries.push({ label: "Send now", icon: "arrow.up.circle", disabled: !canSendNow, onSelect: () => void sendNow(prompt) });
    if (forkEligible) entries.push({ label: "Run in child tab", icon: "arrow.triangle.branch", disabled: !canMutate, onSelect: () => void fork(prompt) });
    if (supportsEdit) entries.push({ label: "Edit prompt…", icon: "pencil", disabled: !canEdit, onSelect: () => setEditing({ prompt, draft: prompt.text }) });
    if (supportsReorder && queued.length >= 2) {
      if (index > 0) {
        entries.push({ label: "Move to top", icon: "arrow.up", disabled: !canReorder, onSelect: () => void commitOrder(movedToEdge(prompt.id, true, queued)) });
        entries.push({ label: "Move earlier", icon: "chevron.up", disabled: !canReorder, onSelect: () => move(prompt, -1) });
      }
      if (index < queued.length - 1) {
        entries.push({ label: "Move later", icon: "chevron.down", disabled: !canReorder, onSelect: () => move(prompt, 1) });
        entries.push({ label: "Move to bottom", icon: "arrow.down", disabled: !canReorder, onSelect: () => void commitOrder(movedToEdge(prompt.id, false, queued)) });
      }
    }
    if (supportsMerge && queued.length >= 2) {
      entries.push({
        label: "Merge with others…",
        icon: "arrow.triangle.branch",
        disabled: !canMerge,
        onSelect: () => { setSelectedIDs(new Set([prompt.id])); setMode("selecting"); },
      });
    }
    if (supportsRemoval) {
      entries.push({ label: "Remove…", icon: "trash", destructive: true, disabled: !canRemove, onSelect: () => void remove(prompt, itemSummary.title) });
    }
    if (!entries.length) return;
    event.preventDefault();
    event.stopPropagation();
    openMenu({ x: event.clientX, y: event.clientY }, entries, { label: `#${index + 1} ${itemSummary.title}` });
  };

  const renderRow = (prompt: QueuedPrompt, index: number) => {
    const itemSummary = queueItemSummary(prompt);
    const forkEligible = isQueueItemForkEligible(prompt, itemSummary, supportsChildTabs, childTabsUnavailable);
    const pillInfo = queueItemPills(prompt, itemSummary, index, {
      isPaused: session?.queuePaused === true,
      activeWaitHold: (session?.activeWaitCount ?? 0) > 0,
      childMergeHold: session?.childMergeHold === true,
    });
    const isOpen = mode === "browse" && expandedIDs.has(prompt.id);
    const isSel = selectedIDs.has(prompt.id);
    const isBusy = busyRowID === prompt.id;

    return (
      <li
        key={prompt.id}
        class={`act-queue-card${isOpen ? " open" : ""}${isSel ? " selected" : ""}${dragID === prompt.id ? " dragging" : ""}${dragOverID === prompt.id ? " drag-over" : ""}`}
        draggable={mode === "reordering" && canReorder}
        onDragStart={(event) => {
          setDragID(prompt.id);
          event.dataTransfer?.setData("text/plain", prompt.id);
        }}
        onDragEnd={() => { setDragID(null); setDragOverID(null); }}
        onDragOver={(event) => {
          if (mode !== "reordering" || !dragID || dragID === prompt.id) return;
          event.preventDefault();
          setDragOverID(prompt.id);
        }}
        onDragLeave={() => { if (dragOverID === prompt.id) setDragOverID(null); }}
        onDrop={(event) => {
          event.preventDefault();
          setDragOverID(null);
          if (!dragID || dragID === prompt.id) return;
          const ids = queued.map((q) => q.id);
          const from = ids.indexOf(dragID);
          const to = ids.indexOf(prompt.id);
          setDragID(null);
          if (from < 0 || to < 0) return;
          const [moved] = ids.splice(from, 1);
          ids.splice(to, 0, moved);
          void commitOrder(ids);
        }}
        onContextMenu={(event) => mode === "browse" && openRowMenu(event, prompt, index, itemSummary, forkEligible)}
      >
        <div class="act-queue-card-top">
          {mode === "selecting" ? (
            <input
              type="checkbox"
              class="act-queue-checkbox"
              aria-label={`Select #${index + 1} for merge`}
              checked={isSel}
              disabled={!canMerge}
              onChange={() => toggleSelect(prompt.id)}
            />
          ) : mode === "reordering" ? (
            <span class="act-queue-grip" aria-hidden="true"><Icon name="line.3.horizontal" size={14} /></span>
          ) : null}
          <span class={`act-queue-ordinal${index === 0 ? " first" : ""}`}>#{index + 1}</span>
          <button
            type="button"
            class="act-queue-card-main"
            aria-expanded={mode === "browse" ? (isOpen ? "true" : "false") : undefined}
            onClick={(event) => {
              if (mode === "selecting") {
                toggleSelect(prompt.id);
              } else if (mode === "browse") {
                if ((event.ctrlKey || event.metaKey) && canMerge && queued.length >= 2) {
                  setMode("selecting");
                  setSelectedIDs(new Set([prompt.id]));
                } else {
                  toggleExpand(prompt.id);
                }
              }
            }}
          >
            <span class="act-queue-card-title">{itemSummary.title}</span>
            {pillInfo.visible.length > 0 ? (
              <span class="act-queue-pills">
                {pillInfo.visible.map((pill) => (
                  <span key={pill.id} class={`act-queue-pill ${pill.tone}`}>
                    <Icon name={pill.icon} size={12} />
                    <span>{pill.label}</span>
                  </span>
                ))}
                {pillInfo.overflowCount > 0 ? (
                  <span class="act-queue-pill neutral">+{pillInfo.overflowCount}</span>
                ) : null}
              </span>
            ) : null}
            {!isOpen && mode === "browse" && itemSummary.excerpt ? (
              <span class="act-queue-card-excerpt">{itemSummary.excerpt}</span>
            ) : null}
          </button>
          <div class="act-queue-card-controls">
            {isBusy ? (
              <span class="act-row-busy"><Spinner label="Updating queued item" /></span>
            ) : mode === "reordering" ? (
              <>
                <button type="button" class="icon-btn act-row-action" aria-label={`Move #${index + 1} earlier`}
                  disabled={!canReorder || index === 0} onClick={() => move(prompt, -1)}>
                  <Icon name="chevron.up" size={14} />
                </button>
                <button type="button" class="icon-btn act-row-action" aria-label={`Move #${index + 1} later`}
                  disabled={!canReorder || index >= queued.length - 1} onClick={() => move(prompt, 1)}>
                  <Icon name="chevron.down" size={14} />
                </button>
              </>
            ) : mode === "browse" ? (
              <button
                type="button"
                class="icon-btn act-queue-menu-btn"
                aria-label={`Actions for #${index + 1}, ${itemSummary.title}`}
                onClick={(event) => openRowMenu(event, prompt, index, itemSummary, forkEligible)}
              >
                <Icon name="ellipsis.circle" size={16} />
              </button>
            ) : null}
          </div>
        </div>
        {isOpen ? (
          <div class="act-queue-card-body">
            {itemSummary.isHandoff ? (
              <div class="act-queue-meta"><Icon name="house" size={12} /><span>From Cantrip Home</span></div>
            ) : null}
            {itemSummary.dependsOn.length > 0 ? (
              <div class="act-queue-meta warning">
                <Icon name="link" size={12} />
                <span>Depends on: {itemSummary.dependsOn.join("; ")}</span>
              </div>
            ) : null}
            {prompt.plan?.reason ? (
              <div class="act-queue-meta"><Icon name="info.circle" size={12} /><span>{prompt.plan.reason}</span></div>
            ) : null}
            <div class="act-prompt-text selectable">{itemSummary.plain.slice(0, 1200)}</div>
            {itemSummary.plain.length > 1200 ? (
              <button type="button" class="act-read-full" onClick={() => setReading(itemSummary.plain)}>Read full prompt</button>
            ) : null}
            {prompt.images?.length ? (
              <div class="act-gallery">
                {prompt.images.map((image, imageIndex) => (
                  <MacImage key={image.id} sessionID={sessionID} image={image} kind="attachment" label={`Attached image ${imageIndex + 1}`} index={imageIndex} />
                ))}
              </div>
            ) : null}
            {(supportsSendNow || forkEligible) ? (
              <div class="act-queue-card-footer">
                {supportsSendNow ? (
                  <button type="button" class="btn primary small" disabled={!canSendNow} onClick={() => void sendNow(prompt)}>
                    <Icon name="arrow.up.circle" size={14} />Send now
                  </button>
                ) : null}
                {forkEligible ? (
                  <button type="button" class="btn small" disabled={!canMutate} onClick={() => void fork(prompt)}>
                    <Icon name="arrow.triangle.branch" size={14} />Run in child tab
                  </button>
                ) : null}
              </div>
            ) : null}
          </div>
        ) : null}
      </li>
    );
  };

  const banner = session ? queueBanner(session) : null;
  const orderedSelected = orderedMergeIDs(selectedIDs, queued);

  const headerActions = (() => {
    if (!session || queued.length < 2) return undefined;
    if (mode !== "browse") {
      return (
        <button type="button" class="btn small" onClick={() => { setMode("browse"); setSelectedIDs(new Set()); }}>
          {mode === "reordering" ? "Done reordering" : "Cancel"}
        </button>
      );
    }
    if (!supportsMerge && !supportsReorder) return undefined;
    return (
      <div class="sh-buttons">
        {supportsMerge ? (
          <button type="button" class="btn small" disabled={!canMerge} onClick={() => { setSelectedIDs(new Set()); setMode("selecting"); }}>
            Select
          </button>
        ) : null}
        {supportsReorder ? (
          <button type="button" class="btn small" disabled={!canReorder} onClick={() => setMode("reordering")}>
            Reorder
          </button>
        ) : null}
      </div>
    );
  })();

  const contents = () => {
    if (!session || session.queuedCount <= 0) {
      return (
        <div class="empty-state act-empty">
          <Icon name="checklist" size={28} />
          <div class="title3">No queued messages</div>
          <p>Accepted prompts appear here while waiting to run.</p>
        </div>
      );
    }
    if (!detail) return <div class="act-loading"><Spinner label="Loading queued messages" /></div>;
    if (!detail.queued) {
      return (
        <div class="empty-state act-empty">
          <Icon name="clock" size={28} />
          <div class="title3">{detail.queuedCount} queued on your Mac</div>
          <p>Update and relaunch Cantrip on your Mac to see the queued message contents.</p>
        </div>
      );
    }
    return (
      <div class="act-content">
        {banner ? (
          <div class={`act-queue-banner ${banner.tone}`} role="status">
            <span class="act-queue-banner-icon"><Icon name={banner.icon} size={16} /></span>
            <div class="act-queue-banner-main">
              <div class="act-queue-banner-title">{banner.title}</div>
              {banner.subtitle ? <div class="act-queue-banner-sub">{banner.subtitle}</div> : null}
              {banner.waitTitles.length > 1 ? (
                <button type="button" class="act-queue-waits-toggle" onClick={() => setShowWaits((v) => !v)}>
                  {showWaits ? "Hide active waits" : `View ${banner.waitTitles.length} active waits`}
                </button>
              ) : null}
              {showWaits && banner.waitTitles.length > 1 ? (
                <ul class="act-queue-waits-list">
                  {banner.waitTitles.map((wt) => <li key={wt}>{wt}</li>)}
                </ul>
              ) : null}
            </div>
            {banner.action ? (
              <button
                type="button"
                class={`btn small${banner.action === "resume" ? " primary" : ""}`}
                disabled={!canMutate}
                onClick={() => void togglePause(banner.action!)}
              >
                {banner.action === "resume" ? "Resume" : "Pause queue"}
              </button>
            ) : null}
          </div>
        ) : null}
        {childTabsUnavailable ? <p class="act-queue-note" role="note">{childTabsUnavailable}</p> : null}
        <ol class="act-queue-cards" aria-label="Queued messages">{queued.map(renderRow)}</ol>
        <div class="act-footnotes">
          <p>
            {mode === "reordering"
              ? "Drag items or use the arrows to adjust execution order."
              : mode === "selecting"
                ? "Select 2 or more items to merge them into one coordinated prompt in queue order."
                : "Click a card to inspect the full prompt, right-click or use ⋯ for actions, or Ctrl+click to select for merge."}
          </p>
        </div>
      </div>
    );
  };

  const sheetTitle = mode === "selecting"
    ? "Select to merge"
    : mode === "reordering"
      ? "Reorder queue"
      : session && session.queuedCount > 0 ? `Queue (${session.queuedCount})` : "Queue";

  const footer = mode === "selecting" ? (
    <>
      <span class="act-strong">{orderedSelected.length ? `${orderedSelected.length} selected` : "Select 2+ items"}</span>
      <span class="spacer" />
      <button type="button" class="btn" disabled={!orderedSelected.length || busyOp} onClick={() => setSelectedIDs(new Set())}>Clear</button>
      <button type="button" class="btn primary" disabled={!canMerge || orderedSelected.length < 2} onClick={() => void mergeSelected()}>
        {orderedSelected.length >= 2 ? `Merge ${orderedSelected.length}` : "Merge"}
      </button>
    </>
  ) : (
    <button type="button" class="btn primary" onClick={props.onClose}>Done</button>
  );

  return (
    <>
      <Sheet title={sheetTitle} onClose={props.onClose} width={620} height={620} actions={headerActions} footer={footer}>
        <DisconnectedNotice text="Disconnected. Showing the last known queue." />
        {contents()}
      </Sheet>
      {reading !== null ? <PromptReader text={reading} onClose={() => setReading(null)} /> : null}
      {editing !== null ? (
        <Sheet title="Edit queued prompt" onClose={() => setEditing(null)} width={560} height={420}
          footer={<>
            <button type="button" class="btn" disabled={busyOp} onClick={() => setEditing(null)}>Cancel</button>
            <button type="button" class="btn primary" disabled={busyOp || !editing.draft.trim()} onClick={() => void saveEdit()}>Save</button>
          </>}>
          <textarea
            class="field"
            style="width:100%;height:100%;min-height:240px;resize:vertical;font:inherit"
            value={editing.draft}
            onInput={(event) => setEditing({ ...editing, draft: (event.target as HTMLTextAreaElement).value })}
          />
        </Sheet>
      ) : null}
    </>
  );
}
