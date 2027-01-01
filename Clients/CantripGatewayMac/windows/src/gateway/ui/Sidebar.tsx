// The sidebar (MacHomeSidebar.swift): Pip, Home's sections, every project tab, and the connection.
import type { JSX } from "preact";
import { useRef, useState } from "preact/hooks";
import { signal } from "@preact/signals";
import type { RemoteSessionSummary } from "../api/types";
import { bridge, shortcut } from "../bridge";
import { now } from "../state/clock";
import { isRunningChecks, isWaitingTab, relativeShort, runningTasks, tabRowDetail, waitingTabs, workingTabs } from "../state/format";
import { tabBackgroundLabel } from "./activity/activityLogic";
import * as nav from "../state/nav";
import * as remote from "../state/remote";
import { collapsedSections, LOOSE_ID, partitionTabs, sectionDropPosition, tabGroups, toggleCollapsed, visibleTabs, type TabGroup } from "../state/sections";
import { Icon, StatusIcon, symbolIcon } from "./icons";
import { confirmDialog, MenuButton, openMenu, Spinner, toast, type MenuEntry } from "./kit";
import { agentsSupported, homeSpaces, sharedRules, sidebarAgents } from "../state/agentsAndSpaces";
import { sanitizeAccentHex } from "./spaces/spaceKit";
import { currentActivity, displayName, resolveMood } from "./pip/mascot";
import { Pip } from "./pip/Pip";
import { mascotName, mascotOutfit } from "./pip/prefs";
import { tabActions } from "./tabActions";
import { voiceState } from "./voice/state";

export function Sidebar(): JSX.Element {
  return (
    <aside class="sidebar" aria-label="Sidebar">
      <div class="sidebar-panel">
        <div class="sidebar-top">
          <button type="button" class="icon-btn" title="Hide Sidebar" aria-label="Hide Sidebar"
            onClick={() => { nav.sidebarHidden.value = true; }}>
            <Icon name="sidebar.left" size={18} />
          </button>
        </div>
        <SidebarHeader />
        <SidebarList />
        <SidebarFooter />
      </div>
    </aside>
  );
}

/** Same mood rules as the iOS Home header, from Home's state even while a tab is open. */
export function homeMood() {
  const home = remote.isHomeSelected.value ? remote.selectedSession.value : remote.homeSummary.value;
  const detail = remote.details.value.get(remote.homeID.value ?? "");
  const transcript = remote.isHomeSelected.value ? detail?.messages ?? [] : [];
  const lastRole = transcript[transcript.length - 1]?.role;
  return resolveMood({
    isConnected: remote.isConnected.value,
    isWorking: home?.isStreaming === true,
    activity: currentActivity(home?.status, transcript),
    isListening: voiceState.value.listening,
    isSpeaking: voiceState.value.speaking,
    needsInput: (home?.pendingInputCount ?? 0) > 0,
    hasProblem: remote.errorMessage.value !== null || (remote.isHomeSelected.value && lastRole === "error"),
  });
}

function SidebarHeader(): JSX.Element {
  const name = displayName(mascotName.value);
  const mood = homeMood();
  const connected = remote.isConnected.value;
  const searchOpen = nav.tabSearchOpen.value;
  return (
    <div class="sidebar-header compact">
      <div class="sidebar-identity">
        <button type="button" class="pip-button compact" title={`Customize ${name}`} aria-label={`${name}, customize the mascot`}
          onClick={() => { nav.sheet.value = { kind: "mascot" }; }}>
          <Pip mood={mood} outfit={mascotOutfit.value} size={36} />
        </button>
        <div class="sidebar-identity-text">
          <div class="name truncate">{name}</div>
          <div class="home-label row" style={{ gap: "5px" }}>
            <span class={`dot ${connected ? "green" : "orange"}`} aria-hidden="true" />
            <span class="truncate">{connected ? "Cantrip Home" : "Reconnecting…"}</span>
          </div>
        </div>
        <button type="button" class={`icon-btn${searchOpen ? " active" : ""}`}
          title={`Search tabs (${shortcut("Ctrl+K")})`} aria-label="Search tabs" aria-pressed={searchOpen}
          onClick={() => {
            nav.tabSearchOpen.value = !searchOpen;
            if (searchOpen) nav.tabSearchQuery.value = "";
          }}>
          <Icon name="magnifyingglass" size={14} />
        </button>
        <button type="button" class="icon-btn" title={`New Tab (${shortcut("Ctrl+T")})`} aria-label="New Tab"
          disabled={!remote.listed.value || remote.isMutating.value}
          onClick={() => void nav.createTab()}>
          <Icon name="plus" size={14} />
        </button>
      </div>
      {searchOpen ? (
        <div class="sidebar-search">
          <Icon name="magnifyingglass" size={12} class="muted" />
          <input
            type="search"
            value={nav.tabSearchQuery.value}
            placeholder="Search tabs…"
            aria-label="Search tabs"
            autoFocus
            onInput={(e) => { nav.tabSearchQuery.value = (e.target as HTMLInputElement).value; }}
            onKeyDown={(e) => { if (e.key === "Escape") { nav.tabSearchOpen.value = false; nav.tabSearchQuery.value = ""; } }}
          />
          {nav.tabSearchQuery.value ? (
            <button type="button" class="icon-btn" aria-label="Clear search" onClick={() => { nav.tabSearchQuery.value = ""; }}>
              <Icon name="xmark" size={12} />
            </button>
          ) : null}
        </div>
      ) : null}
    </div>
  );
}

function QuickNavGrid(): JSX.Element {
  const openID = nav.openTabID.value;
  const openAgent = nav.openAgentID.value;
  const openSpace = nav.openSpaceID.value;
  const atHome = openID === null && openAgent === null && openSpace === null && nav.logID.value === null;
  const spacesCount = homeSpaces.value.length;
  const spacesActive = openSpace !== null || (atHome && nav.section.value === "spaces");
  const tiles: Array<{
    id: string;
    title: string;
    icon: "bubble.left.and.bubble.right" | "checklist" | "square.grid.2x2" | "sparkles";
    active: boolean;
    badge?: string;
    shortcutHint: string;
    onClick: () => void;
  }> = [
    {
      id: "chat", title: "Chat", icon: "bubble.left.and.bubble.right",
      active: atHome && nav.section.value === "chat",
      badge: sectionBadge("chat") > 0 ? String(sectionBadge("chat")) : undefined,
      shortcutHint: shortcut("Ctrl+1"),
      onClick: () => nav.showHome("chat"),
    },
    {
      id: "tasks", title: "Tasks", icon: "checklist",
      active: atHome && nav.section.value === "tasks",
      badge: sectionBadge("tasks") > 0 ? String(sectionBadge("tasks")) : undefined,
      shortcutHint: shortcut("Ctrl+2"),
      onClick: () => nav.showHome("tasks"),
    },
    {
      id: "spaces", title: "Spaces", icon: "sparkles",
      active: spacesActive,
      badge: spacesCount > 0 ? String(spacesCount > 9 ? "9+" : spacesCount) : undefined,
      shortcutHint: shortcut("Ctrl+3"),
      onClick: () => nav.showHome("spaces"),
    },
    {
      id: "artifacts", title: "Artifacts", icon: "square.grid.2x2",
      active: atHome && nav.section.value === "artifacts",
      shortcutHint: shortcut("Ctrl+4"),
      onClick: () => nav.showHome("artifacts"),
    },
  ];
  return (
    <div class="quick-nav-grid" role="group" aria-label="Home quick navigation">
      {tiles.map((t) => (
        <button key={t.id} type="button" class={`quick-nav-tile${t.active ? " active" : ""}`}
          aria-current={t.active ? "true" : "false"} title={`${t.title} (${t.shortcutHint})`}
          data-section={t.id} onClick={t.onClick}>
          <Icon name={t.icon} size={14} class="tile-icon" />
          <span class="tile-label truncate">{t.title}</span>
          {t.badge ? <span class="tile-badge">{t.badge}</span> : null}
        </button>
      ))}
    </div>
  );
}

function AgentsSidebarSection(): JSX.Element | null {
  const [collapsed, setCollapsed] = useState(false);
  if (!agentsSupported.value && sidebarAgents.value.length === 0) return null;
  const list = sidebarAgents.value;
  const openAgent = nav.openAgentID.value;
  return (
    <div class="sidebar-agents-block">
      <div class="sidebar-section" role="heading" aria-level={2}>
        <button type="button" class="section-toggle" aria-expanded={!collapsed} onClick={() => setCollapsed((v) => !v)}>
          <Icon name="chevron.right" size={12} class={collapsed ? "" : "rotated"} />
          <span class="truncate">Agents</span>
          <span class="count-muted">{list.length}</span>
        </button>
        <span class="grow" />
        <button type="button" class="icon-btn" title={`Shared Rule Library (${sharedRules.value.length})`} aria-label="Shared Rule Library"
          onClick={() => { nav.sheet.value = { kind: "ruleLibrary" }; }}>
          <Icon name="books.vertical" size={14} />
        </button>
        <button type="button" class="icon-btn" title="New Specialist Agent" aria-label="New Specialist Agent"
          onClick={() => { nav.sheet.value = { kind: "agentCreator" }; }}>
          <Icon name="plus" size={14} />
        </button>
      </div>
      {!collapsed ? (
        list.length === 0 ? (
          <button type="button" class="sidebar-new-section" onClick={() => { nav.sheet.value = { kind: "agentCreator" }; }}>
            <Icon name="sparkles" class="row-icon" size={14} />
            <span class="label">Create Specialist Agent…</span>
          </button>
        ) : (
          list.map((agent) => {
            const accent = sanitizeAccentHex(agent.accent);
            const current = openAgent === agent.id && nav.openSpaceID.value === null;
            return (
              <button
                key={agent.id}
                type="button"
                class="sidebar-row agent-row"
                aria-current={current ? "true" : "false"}
                title={agent.subtitle || agent.name}
                onClick={() => nav.openAgent(agent.id)}
                onContextMenu={(event) => {
                  event.preventDefault();
                  openMenu({ x: event.clientX, y: event.clientY }, [
                    { label: `Open ${agent.name}`, icon: "bubble.left.and.bubble.right", onSelect: () => nav.openAgent(agent.id) },
                    { label: "Edit Profile…", icon: "pencil", onSelect: () => { nav.sheet.value = { kind: "agentEditor", agentID: agent.id }; } },
                    { label: "Shared Rule Library…", icon: "books.vertical", onSelect: () => { nav.sheet.value = { kind: "ruleLibrary" }; } },
                  ], { label: `${agent.name} actions` });
                }}
              >
                <span class="agent-mini-badge" style={{ background: `${accent}24`, color: accent }}>
                  <Icon name={symbolIcon(agent.icon) ?? "sparkles"} size={12} />
                </span>
                <span class="label truncate">{agent.name}</span>
                {agent.isStreaming ? <Spinner size="small" tint="tint" /> : null}
              </button>
            );
          })
        )
      ) : null}
    </div>
  );
}

function sectionBadge(id: nav.Section): number {
  const home = remote.isHomeSelected.value ? remote.selectedSession.value : remote.homeSummary.value;
  if (id === "chat") return home?.isCantripHome ? home.pendingInputCount ?? 0 : 0;
  if (id === "tasks") return runningTasks(remote.homeTasks.value?.tasks) + remote.pendingDecisionsCount.value;
  return 0;
}

/** Bumped when this device collapses or expands a section (kept in localStorage per Mac). */
const collapseRevision = signal(0);
const collapseScope = () => remote.hostStatus.value.server || "default";

function sectionMenu(group: TabGroup): MenuEntry[] {
  const mutating = remote.isMutating.value;
  const fail = (error: Error) => toast(`Section change failed: ${error.message}`);
  const entries: MenuEntry[] = [];
  const section = group.section;
  if (section) {
    const sections = remote.tabSections.value;
    entries.push(
      { label: "Rename Section", icon: "pencil", disabled: mutating, onSelect: () => { nav.sheet.value = { kind: "sectionName", sectionID: section.id }; } },
      { label: "New Tab Here", icon: "plus", disabled: mutating, onSelect: () => void newTabIn(section.id) },
      { kind: "separator" },
      { label: "Move Section Up", icon: "arrow.up", disabled: mutating || sections[0]?.id === section.id, onSelect: () => void remote.moveSection(section.id, -1).catch(fail) },
      { label: "Move Section Down", icon: "arrow.down", disabled: mutating || sections[sections.length - 1]?.id === section.id, onSelect: () => void remote.moveSection(section.id, 1).catch(fail) },
      { kind: "separator" },
      { label: group.sessions.length ? "Delete Section…" : "Delete Section", icon: "trash", destructive: true, disabled: mutating, onSelect: () => void deleteSection(group) },
      { kind: "header", label: "Its tabs move back to Tabs." },
      { kind: "separator" },
    );
  }
  entries.push({ label: "New Section…", icon: "folder", disabled: mutating, onSelect: () => { nav.sheet.value = { kind: "sectionName" }; } });
  return entries;
}

/** Moves a section and keeps keyboard focus on its header. */
async function moveSectionTo(id: string, position: number): Promise<void> {
  try {
    await remote.moveSectionTo(id, position);
  } catch (error) {
    toast(`Section change failed: ${(error as Error).message}`);
  }
  document.querySelector<HTMLElement>(`[data-section-id="${CSS.escape(id)}"] .section-toggle`)?.focus();
}

/** Empty sections go at once; a section with tabs asks first. Its tabs move back to Tabs; none close. */
async function deleteSection(group: TabGroup): Promise<void> {
  const section = group.section;
  if (!section) return;
  const count = group.sessions.length;
  if (count && !(await confirmDialog({
    title: `Delete “${section.name}”?`,
    message: `Its ${count === 1 ? "tab moves" : `${count} tabs move`} back to Tabs. No tabs are closed.`,
    confirm: "Delete Section", destructive: true,
  }))) return;
  try {
    await remote.deleteSection(section.id);
  } catch (error) {
    toast(`Section change failed: ${(error as Error).message}`);
  }
}

async function newTabIn(sectionID: string): Promise<void> {
  try {
    const session = await remote.createTabInSection(sectionID);
    nav.openTab(session.id);
  } catch (error) {
    toast(`New tab failed: ${(error as Error).message}`);
  }
}

function SidebarList(): JSX.Element {
  const allTabs = remote.sessions.value;
  const searchQuery = nav.tabSearchQuery.value.trim().toLowerCase();
  const tabs = searchQuery
    ? allTabs.filter((t) => `${remote.tabTitle(t)} ${t.workdir ?? ""} ${t.preview ?? ""}`.toLowerCase().includes(searchQuery))
    : allTabs;
  const openID = nav.openTabID.value;
  const working = workingTabs(tabs);
  const waiting = waitingTabs(tabs);
  const hasHome = remote.homeSummary.value !== null || !remote.listed.value;
  const [drag, setDrag] = useState<{ id: string; over: string | null; after: boolean } | null>(null);
  const [overSection, setOverSection] = useState<string | null>(null);
  /** A section header being dragged onto another to reorder. */
  const [sectionDrag, setSectionDrag] = useState<string | null>(null);
  /** Per-group Idle disclosures start auto-collapsed so Active/Busy/Pinned tabs stay at the top. */
  const [expandedIdleGroups, setExpandedIdleGroups] = useState<Set<string>>(() => new Set());
  const listRef = useRef<HTMLDivElement>(null);
  const groups = searchQuery ? null : tabGroups(tabs, remote.tabSections.value);
  void collapseRevision.value;
  const collapsed = collapsedSections(localStorage, collapseScope());

  const toggleIdleGroup = (key: string) => {
    setExpandedIdleGroups((prev) => {
      const next = new Set(prev);
      if (next.has(key)) next.delete(key);
      else next.add(key);
      return next;
    });
  };

  const renderPartitionedTabs = (items: RemoteSessionSummary[], groupKey: string): JSX.Element[] => {
    if (searchQuery) return items.map((session) => tabRow(session));
    const { active, idle } = partitionTabs(items, openID);
    const idleOpen = expandedIdleGroups.has(groupKey);
    const rows: JSX.Element[] = active.map((session) => tabRow(session));
    if (idle.length > 0) {
      rows.push(
        <button
          key={`idle-toggle-${groupKey}`}
          type="button"
          class="sidebar-idle-toggle"
          aria-expanded={idleOpen}
          data-id={groupKey === "flat" ? "sidebar.idleHeader" : `sidebar.idle.${groupKey}`}
          onClick={() => toggleIdleGroup(groupKey)}
        >
          <Icon name="chevron.right" size={12} class={idleOpen ? "rotated" : ""} />
          <span>Idle</span>
          <span class="count-muted">({idle.length})</span>
        </button>,
      );
      if (idleOpen) {
        rows.push(...idle.map((session) => tabRow(session)));
      }
    }
    return rows;
  };

  const onListKeyDown = (event: KeyboardEvent) => {
    if (event.key !== "ArrowDown" && event.key !== "ArrowUp") return;
    const rows = Array.from(listRef.current?.querySelectorAll<HTMLElement>(".sidebar-row") ?? []);
    const index = rows.indexOf(document.activeElement as HTMLElement);
    if (index < 0) return;
    event.preventDefault();
    if (event.altKey) {
      // Alt+Up/Down reorders the focused tab, like the Mac's Move Tab Up/Down.
      const id = (document.activeElement as HTMLElement).dataset.tabId;
      const tabIndex = tabs.findIndex((item) => item.id === id);
      const target = tabs[tabIndex + (event.key === "ArrowUp" ? -1 : 1)];
      if (id && target && tabs[tabIndex].supportsTabReordering) {
        void remote.moveTab(id, target.id, event.key === "ArrowDown").catch((error) => toast(`Move failed: ${error.message}`));
      }
      return;
    }
    const next = rows[index + (event.key === "ArrowDown" ? 1 : -1)];
    if (next) { next.focus(); next.click(); }
  };

  return (
    <div class="sidebar-list" ref={listRef} role="navigation" aria-label="Home and tabs" onKeyDown={onListKeyDown}>
      {hasHome ? <QuickNavGrid /> : <div class="sidebar-empty">Cantrip Home is off on the Mac.</div>}
      <AgentsSidebarSection />
      {groups ? groups.map((group) => {
        const isCollapsed = collapsed.has(group.id);
        const groupWorking = workingTabs(group.sessions);
        const groupWaiting = waitingTabs(group.sessions);
        return [
          <div key={`section-${group.id}`}
            class={`sidebar-section tab-section${overSection === group.id ? " drop-target" : ""}${sectionDrag === group.id ? " dragging" : ""}`}
            role="heading" aria-level={2} data-section-id={group.id}
            // Sections reorder by dragging their header onto another (onto Tabs: last), or Alt+Up/Down.
            draggable={group.section !== null && !remote.isMutating.value}
            onDragStart={(event) => {
              if (!group.section) return;
              setSectionDrag(group.id);
              event.dataTransfer?.setData("text/plain", `cantrip-section:${group.id}`);
              if (event.dataTransfer) event.dataTransfer.effectAllowed = "move";
            }}
            onDragEnd={() => { setSectionDrag(null); setOverSection(null); }}
            onContextMenu={(event) => { event.preventDefault(); openMenu({ x: event.clientX, y: event.clientY }, sectionMenu(group), { label: `${group.name} section` }); }}
            onDragOver={(event) => { if (drag || (sectionDrag && sectionDrag !== group.id)) { event.preventDefault(); setOverSection(group.id); } }}
            onDragLeave={() => setOverSection(null)}
            onDrop={(event) => {
              event.preventDefault();
              setOverSection(null);
              if (drag) void remote.fileTab(drag.id, group.section?.id ?? null).catch((error) => toast(`Move failed: ${error.message}`));
              else if (sectionDrag && sectionDrag !== group.id) void moveSectionTo(sectionDrag, sectionDropPosition(remote.tabSections.value, group.id));
              setDrag(null);
              setSectionDrag(null);
            }}>
            <button type="button" class="section-toggle" aria-expanded={!isCollapsed}
              aria-keyshortcuts={group.section ? "Alt+ArrowUp Alt+ArrowDown" : undefined}
              title={(isCollapsed ? `Show ${group.name}'s tabs` : `Hide ${group.name}'s idle tabs`)
                + (group.section ? ". Drag onto another section, or press Alt+↑/↓, to reorder." : "")}
              onKeyDown={(event) => {
                if (!event.altKey || !group.section || (event.key !== "ArrowUp" && event.key !== "ArrowDown")) return;
                event.preventDefault();
                event.stopPropagation();
                const index = remote.tabSections.value.findIndex((section) => section.id === group.id);
                void moveSectionTo(group.id, index + (event.key === "ArrowUp" ? -1 : 1));
              }}
              onClick={() => { toggleCollapsed(localStorage, collapseScope(), group.id); collapseRevision.value += 1; }}>
              <Icon name="chevron.right" size={12} class={isCollapsed ? "" : "rotated"} />
              <span class="truncate">{group.name}</span>
              <span class="count-muted">{group.sessions.length}</span>
            </button>
            <span class="grow" />
            {groupWorking > 0 ? <span class="working">{groupWorking} working</span> : null}
            {groupWaiting > 0 ? <span class="waiting"><Icon name="hourglass" size={12} />{groupWaiting} waiting</span> : null}
            <button type="button" class="icon-btn" title={group.section ? `New Tab in ${group.name}` : `New Tab (${shortcut("Ctrl+T")})`}
              aria-label={group.section ? `New Tab in ${group.name}` : "New Tab"}
              disabled={!remote.listed.value || remote.isMutating.value}
              onClick={() => void (group.section ? newTabIn(group.section.id) : nav.createTab())}>
              <Icon name="plus" size={14} />
            </button>
            <button type="button" class="icon-btn" title={`${group.name} section options`} aria-label={`${group.name} section options`}
              onClick={(event) => openMenu(event.currentTarget as HTMLElement, sectionMenu(group), { align: "end", label: `${group.name} section` })}>
              <Icon name="ellipsis" size={14} />
            </button>
          </div>,
          ...(isCollapsed
            ? visibleTabs(group, true, openID).map((session) => tabRow(session))
            : renderPartitionedTabs(group.sessions, group.id)),
        ];
      }) : <>
        <div class="sidebar-section" role="heading" aria-level={2}>
          <span>{searchQuery ? `Results · ${tabs.length}` : `Tabs · ${tabs.length}`}</span>
          <span class="grow" />
          {working > 0 ? <span class="working">{working} working</span> : null}
          {waiting > 0 ? <span class="waiting"><Icon name="hourglass" size={12} />{waiting} waiting</span> : null}
          <button type="button" class="icon-btn" title={`New Tab (${shortcut("Ctrl+T")})`} aria-label="New Tab"
            disabled={!remote.listed.value || remote.isMutating.value} onClick={() => void nav.createTab()}>
            <Icon name="plus" size={14} />
          </button>
        </div>
        {renderPartitionedTabs(tabs, "flat")}
      </>}
      {!tabs.length && remote.listed.value ? <div class="sidebar-empty">No tabs yet</div> : null}
      {remote.supportsTabSections.value ? (
        // Not a .sidebar-row: arrow keys select rows, and this one opens a sheet.
        <button type="button" class="sidebar-new-section" disabled={remote.isMutating.value}
          title="Add an empty section. Drop tabs on its header or use Move to Section."
          onClick={() => { nav.sheet.value = { kind: "sectionName" }; }}>
          <Icon name="folder.badge.plus" class="row-icon" />
          <span class="label">New Section</span>
        </button>
      ) : null}
    </div>
  );

  function tabRow(session: RemoteSessionSummary): JSX.Element {
    return (
        <TabRow key={session.id} session={session} current={openID === session.id}
          dragClass={drag && drag.over === session.id && drag.id !== session.id ? (drag.after ? " drop-after" : " drop-before") : drag?.id === session.id ? " dragging" : ""}
          onDragStart={() => setDrag({ id: session.id, over: null, after: false })}
          onDragOver={(after) => setDrag((value) => (value ? { ...value, over: session.id, after } : value))}
          onDrop={() => {
            if (drag && drag.id !== session.id && session.supportsTabReordering) {
              void remote.moveTab(drag.id, session.id, drag.after).catch((error) => toast(`Move failed: ${error.message}. Refresh before trying again.`));
            }
            setDrag(null);
          }}
          onDragEnd={() => { setDrag(null); setOverSection(null); }} />
    );
  }
}

function TabRow(props: {
  session: RemoteSessionSummary;
  current: boolean;
  dragClass: string;
  onDragStart: () => void;
  onDragOver: (after: boolean) => void;
  onDrop: () => void;
  onDragEnd: () => void;
}): JSX.Element {
  const { session } = props;
  const title = remote.tabTitle(session);
  const detail = tabRowDetail(session);
  const age = session.lastActivityAt ? relativeShort(new Date(session.lastActivityAt * 1000), now.value) : null;
  const status = (session.pendingInputCount ?? 0) > 0
    ? <StatusIcon kind="needsInput" size={15} />
    : session.isStreaming ? <Spinner size="small" tint="tint" />
    : isRunningChecks(session) ? <Icon name="checklist" size={14} class="checks" />
    : isWaitingTab(session) ? <Icon name="hourglass" size={14} class="waiting" />
    : <span class="dot gray" />;
  const lock = session.isLocalPrivate ? <Icon name="lock.shield.fill" size={12} /> : session.isLocked ? <Icon name="lock.fill" size={12} /> : null;
  const stacked = session.child?.stackedOnTitle?.trim() ? `stacked on ${session.child.stackedOnTitle.trim()}` : null;
  const parent = session.parentID ? `child tab of ${session.child?.parentTitle || "another tab"}` : null;
  const background = Math.max(0, session.backgroundTaskCount ?? 0);
  const label = [title, parent, stacked, session.isLocalPrivate ? "Self-hosted, saved" : session.isLocked ? "Locked" : null, detail?.text,
    background ? tabBackgroundLabel(background) : null, age && age !== "now" ? `${age} ago` : age ? "just now" : null]
    .filter(Boolean).join(", ");
  const hover = session.child
    ? `Child tab of ${session.child.parentTitle}${stacked ? ` · ${stacked}` : ""} · ${session.child.statusLine}`
    : detail?.text ?? title;
  return (
    <button type="button" class={`sidebar-row${session.parentID ? " child-tab" : ""}${props.dragClass}`} aria-current={props.current ? "true" : "false"}
      data-tab-id={session.id} title={hover} aria-label={label}
      draggable={session.supportsTabReordering}
      onClick={() => nav.openTab(session.id)}
      onContextMenu={(event) => { event.preventDefault(); openMenu({ x: event.clientX, y: event.clientY }, tabActions(session), { label: `${title} actions` }); }}
      onDragStart={(event) => {
        event.dataTransfer?.setData("text/plain", `cantrip-tab:${session.id}`);
        if (event.dataTransfer) event.dataTransfer.effectAllowed = "move";
        props.onDragStart();
      }}
      onDragOver={(event) => {
        event.preventDefault();
        const box = (event.currentTarget as HTMLElement).getBoundingClientRect();
        props.onDragOver(event.clientY > box.top + box.height / 2);
      }}
      onDrop={(event) => { event.preventDefault(); props.onDrop(); }}
      onDragEnd={props.onDragEnd}>
      {session.parentID ? <span class="child-guide" aria-hidden="true" /> : null}
      <span class="tab-status" aria-hidden="true">{status}</span>
      <span class="label row" style={{ gap: "3px" }}>
        {session.parentID ? <Icon name="arrow.triangle.branch" size={12} class="child-glyph" /> : null}
        {lock}<span class="truncate">{title}</span>
        {stacked ? <span class="caption muted truncate">{stacked}</span> : null}
      </span>
      {background ? (
        <span class="tab-background tint-active" aria-hidden="true" title={tabBackgroundLabel(background)}>
          <Icon name="gearshape.2" size={12} />{background}
        </span>
      ) : null}
      {age ? <span class="age" aria-hidden="true">{age}</span> : null}
    </button>
  );
}

function SidebarFooter(): JSX.Element {
  const connection = remote.connection.value;
  const host = remote.hostStatus.value;
  const servers = remote.hostServers.value;
  const isLocal = remote.isLocalHost.value;
  const isFallback = remote.isFallbackRoute.value;
  const connected = connection.state === "connected";
  const where = remote.endpointHost.value;
  const text = connected ? where : connection.state === "connecting" ? "Connecting…" : "Reconnecting…";
  const hostLabel = host.server || (isLocal ? "This PC" : "your Mac");
  const hasMenu = servers.length > 0 && typeof bridge.switchServer === "function";

  const hostMenuEntries = (): MenuEntry[] => [
    { kind: "header", label: "Switch Cantrip Host" },
    ...servers.map<MenuEntry>((srv) => ({
      label: srv.name,
      icon: srv.isLocal ? "desktopcomputer" : "server",
      checked: srv.selected,
      onSelect: () => {
        if (srv.selected) return;
        void bridge.switchServer?.(srv.id).then((res) => {
          if (res?.error) toast(`Couldn't switch host: ${res.error}`);
        });
      },
    })),
    { kind: "separator" },
    { label: "Connection & Host Settings…", icon: "gearshape", onSelect: () => bridge.openSettings() },
  ];

  const triggerLabel = `Cantrip host: ${connected ? "Connected" : "Not connected"}, ${where}${isFallback ? ", Fallback HTTPS" : ""}`;
  const triggerTitle = connected ? `Connected to ${hostLabel} · ${host.route}` : connection.message || `Can't reach ${hostLabel}`;
  const triggerBody = (
    <>
      <span class={`dot ${connected ? "green" : "gray"}`} />
      <span class="truncate grow" style={{ textAlign: "left" }}>{text}</span>
      {connected && isFallback ? <span class="route-badge fallback" title="Connected via Fallback HTTPS">Fallback</span> : null}
      {hasMenu ? <Icon name="arrow.up.arrow.down" size={12} class="muted" /> : null}
    </>
  );

  return (
    <div class="sidebar-footer">
      {hasMenu ? (
        <MenuButton
          class="connection btn plain"
          label={triggerLabel}
          title={triggerTitle}
          align="start"
          entries={hostMenuEntries}
        >
          {triggerBody}
        </MenuButton>
      ) : (
        <button type="button" class="connection btn plain" style={{ justifyContent: "flex-start" }}
          title={triggerTitle} aria-label={triggerLabel} onClick={() => bridge.openSettings()}>
          {triggerBody}
        </button>
      )}
      {!connected && connection.state === "reconnecting" ? (
        <button type="button" class="btn link" style={{ justifyContent: "flex-start", fontSize: "12px" }} onClick={() => bridge.openSettings()}>
          <Icon name="antenna.radiowaves.left.and.right" size={14} /> Connection Settings…
        </button>
      ) : null}
    </div>
  );
}
