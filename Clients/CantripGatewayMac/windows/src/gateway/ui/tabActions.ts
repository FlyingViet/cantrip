// A tab's action menu (CantripTabActions.swift): the sidebar's context menu and a tab's More menu.
import type { RemoteSessionSummary } from "../api/types";
import { isBusy, startFreshSupport } from "../state/format";
import { sectionOf } from "../state/sections";
import * as nav from "../state/nav";
import * as remote from "../state/remote";
import { confirmDialog, toast, type MenuEntry } from "./kit";

async function run(label: string, work: () => Promise<unknown>): Promise<void> {
  try {
    await work();
  } catch (error) {
    toast(`${label} failed: ${(error as Error).message}`);
  }
}

export function startFreshEntry(session: RemoteSessionSummary): MenuEntry[] {
  const support = startFreshSupport(session);
  if (support === false) return [];
  return [{
    label: support === undefined ? "Start Fresh (update Cantrip on the Mac)" : "Start Fresh",
    icon: "arrow.uturn.backward",
    disabled: remote.isMutating.value || isBusy(session) || support !== true,
    onSelect: () => void run("Start Fresh", () => remote.startFresh(session.id)),
  }];
}

export function tabActions(session: RemoteSessionSummary): MenuEntry[] {
  const list = remote.sessions.value;
  const index = list.findIndex((item) => item.id === session.id);
  const mutating = remote.isMutating.value;
  const entries: MenuEntry[] = [];
  const parentID = session.parentID;
  if (parentID) {
    entries.push({ label: "Open Parent Tab", icon: "arrow.triangle.branch", onSelect: () => nav.openTab(parentID) }, { kind: "separator" });
  }
  entries.push({ label: "Mac Permissions & View Mac", icon: "desktopcomputer", onSelect: () => { nav.sheet.value = { kind: "macAccess" }; } });
  entries.push({ label: "Background Windows", icon: "macwindow.on.rectangle", onSelect: () => { nav.sheet.value = { kind: "agentWindows" }; } });
  // The Muse tab has no model, conversation or tools of Cantrip's.
  if (!session.isMuse) {
    entries.push({ label: "MCP Servers", icon: "point.3.connected", onSelect: () => { nav.sheet.value = { kind: "mcpServers", tabID: session.id }; } });
    entries.push({ label: "Skills & Rules", icon: "books.vertical", onSelect: () => { nav.sheet.value = { kind: "skills" }; } });
  }
  if (session.supportsInputRequests) {
    entries.push({
      label: "View Questions in Chat", icon: "questionmark.circle",
      onSelect: () => { nav.sheet.value = { kind: "inputRequests", sessionID: session.id }; },
    });
    // GitHub sign-in is the Mac's, not the tab's: Settings > Tools & sign-ins.
  }
  if (!session.isMuse) {
    entries.push(
      {
        label: session.isLocalPrivate ? "Private Local Settings" : "Model Settings", icon: "slider.horizontal.3", disabled: mutating,
        onSelect: () => nav.openModelSettings(session),
      },
      ...startFreshEntry(session),
    );
  }
  entries.push(
    {
      label: "Rename Tab", icon: "pencil", disabled: mutating || !session.supportsTabMetadata,
      onSelect: () => { nav.sheet.value = { kind: "rename", sessionID: session.id }; },
    },
    {
      label: session.isLocked ? "Unlock Tab" : "Lock Tab", icon: "lock.fill",
      disabled: mutating || !session.supportsTabMetadata || session.isLocalPrivate || session.isMuse === true,
      onSelect: () => void run(session.isLocked ? "Unlock" : "Lock", () => remote.updateTab(session.id, { isLocked: !session.isLocked })),
    },
  );
  if (remote.supportsTabSections.value && session.supportsTabSections) {
    const sections = remote.tabSections.value;
    const current = sectionOf(session, sections);
    entries.push(
      { kind: "separator" },
      { kind: "header", label: "Move to Section" },
      {
        label: "Tabs", checked: current === null, disabled: mutating,
        onSelect: () => void run("Move", () => remote.fileTab(session.id, null)),
      },
      ...sections.map((section) => ({
        label: section.name, checked: current === section.id, disabled: mutating,
        onSelect: () => void run("Move", () => remote.fileTab(session.id, section.id)),
      })),
      {
        label: "New Section…", icon: "folder" as const, disabled: mutating,
        onSelect: () => { nav.sheet.value = { kind: "sectionName", fileTabID: session.id }; },
      },
    );
  }
  const runsOn = remote.clusterDevices.value.length > 1 && !session.isMuse && !session.isLocalPrivate
    ? session.device?.name ?? remote.clusterDevices.value.find((device) => device.current)?.name : undefined;
  if (runsOn) {
    entries.push({
      label: `Runs On ${runsOn}…`, icon: "desktopcomputer", disabled: mutating,
      onSelect: () => { nav.sheet.value = { kind: "tabDevice", sessionID: session.id }; },
    });
  }
  if (session.isLocalPrivate) entries.push({ kind: "header", label: "Permanent tab. History saved; self-hosted models only." });
  if (session.isMuse) entries.push({ kind: "header", label: "Your Muse chat. What you send here goes to your Muse; the tab stays while Muse is on." });
  if (!session.supportsTabMetadata) entries.push({ kind: "header", label: "Update Cantrip on the Mac to rename or lock tabs." });
  entries.push({ kind: "separator" });
  if (session.supportsTabReordering) {
    entries.push(
      {
        label: "Move Tab Up", icon: "arrow.up", disabled: mutating || index <= 0,
        onSelect: () => void run("Move", () => remote.moveTab(session.id, list[index - 1].id, false)),
      },
      {
        label: "Move Tab Down", icon: "arrow.down", disabled: mutating || index < 0 || index >= list.length - 1,
        onSelect: () => void run("Move", () => remote.moveTab(session.id, list[index + 1].id, true)),
      },
    );
  } else if (parentID) {
    entries.push({ kind: "header", label: `Child tab of ${session.child?.parentTitle || "another tab"}. It stays under it until its work merges.` });
  } else if (session.device?.id) {
    entries.push({ kind: "header", label: `It keeps its place in the list while it runs on ${session.device.name || "another device"}.` });
  } else {
    entries.push({ kind: "header", label: "Update Cantrip on the Mac to reorder tabs." });
  }
  entries.push(
    { kind: "separator" },
    {
      label: "Close Tab", icon: "xmark", destructive: true, disabled: mutating || session.isLocked,
      onSelect: () => void nav.closeTab(session.id),
    },
  );
  return entries;
}

/** Confirms before closing a busy tab (its run stops). */
export async function confirmClose(session: RemoteSessionSummary): Promise<void> {
  if (isBusy(session)) {
    const ok = await confirmDialog({
      title: `Close ${remote.tabTitle(session)}?`, message: "It's still working. Closing stops its run.", confirm: "Close Tab", destructive: true,
    });
    if (!ok) return;
  }
  await nav.closeTab(session.id);
}
