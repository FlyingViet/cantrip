// The unified toolbar (MacHomeWindow.swift): title + subtitle, then Home's or the open tab's controls.
import type { JSX } from "preact";
import { useState } from "preact/hooks";
import { DELIVERY_MODES, type DeliveryMode } from "../api/types";
import { bridge, shortcut } from "../bridge";
import { abbreviatePath, homeBackgroundActive, isBusy, isWaitingTab, tabState } from "../state/format";
import { agents, homeSpaces } from "../state/agentsAndSpaces";
import * as nav from "../state/nav";
import * as remote from "../state/remote";
import { Icon } from "./icons";
import { inspectorAttentionCount } from "./inspector/InspectorPane";
import { confirmDialog, MenuButton, Sheet, toast, type MenuEntry } from "./kit";
import { agentWindowsLabel } from "./sheets/sheetLogic";
import { startFreshEntry, tabActions } from "./tabActions";
import { TerminalButton } from "./transcript/TerminalPane";

export const DELIVERY_TITLES: Record<DeliveryMode, string> = { auto: "Auto", queue: "Queue", interrupt: "Redirect", inject: "Inject" };

function title(): string {
  if (nav.logID.value) return "Background Log";
  if (nav.openSpaceID.value) {
    return homeSpaces.value.find((s) => s.id === nav.openSpaceID.value)?.name ?? "Interactive Space";
  }
  if (nav.openAgentID.value) {
    return agents.value.find((a) => a.id === nav.openAgentID.value)?.name ?? "Specialist Agent";
  }
  if (nav.openTabID.value) return remote.tabTitle(remote.selectedSession.value);
  return nav.SECTIONS.find((item) => item.id === nav.section.value)?.title ?? "Chat";
}

function subtitle(): string {
  if (nav.logID.value) return "Cantrip Home · reports from background runs";
  if (nav.openSpaceID.value) {
    return homeSpaces.value.find((s) => s.id === nav.openSpaceID.value)?.subtitle ?? "Interactive Space";
  }
  if (nav.openAgentID.value) {
    const agent = agents.value.find((a) => a.id === nav.openAgentID.value);
    const session = remote.selectedSession.value;
    if (session?.isStreaming) return session.status?.trim() || "Working…";
    return agent?.subtitle || "Specialist Agent";
  }
  // Tasks and Artifacts have only a title on the Mac.
  if (!nav.openTabID.value && nav.section.value !== "chat") return "";
  if (nav.paused.value) return "Agent paused";
  const session = remote.selectedSession.value;
  const connection = remote.connection.value;
  if (nav.openTabID.value) {
    const state = tabState(session, connection.state);
    return session?.workdir ? `${state} · ${abbreviatePath(session.workdir)}` : state;
  }
  if (nav.section.value === "chat" && session?.isStreaming) return session.status?.trim() || "Working…";
  if (connection.state === "connected") return remote.endpointHost.value;
  return connection.state === "connecting" ? "Connecting…" : "Reconnecting…";
}

function InspectorToggleButton(): JSX.Element {
  const open = nav.inspectorOpen.value;
  const attn = inspectorAttentionCount();
  return (
    <div class="glass-group">
      <button type="button" class={`glass-btn${open ? " active" : ""}`}
        aria-label={open ? "Hide Inspector" : "Show Inspector"}
        aria-pressed={open}
        title={`${open ? "Hide" : "Show"} Inspector (${shortcut("Ctrl+]")})`}
        data-id="toolbar.inspector"
        onClick={() => nav.toggleInspector()}>
        <Icon name="sidebar.right" size={18} />
        {!open && attn > 0 ? <span class="badge" aria-hidden="true">{attn > 9 ? "9+" : attn}</span> : null}
      </button>
    </div>
  );
}

export function Toolbar(): JSX.Element {
  const tab = nav.openTabID.value !== null;
  const agent = nav.openAgentID.value !== null;
  const space = nav.openSpaceID.value !== null;
  const log = nav.logID.value !== null;
  return (
    <header class="toolbar">
      {nav.sidebarHidden.value ? (
        <button type="button" class="glass-btn" title="Show Sidebar" aria-label="Show Sidebar" onClick={() => { nav.sidebarHidden.value = false; }}>
          <Icon name="sidebar.left" size={18} />
        </button>
      ) : null}
      {log ? (
        <div class="glass-group">
          <button type="button" class="glass-btn" aria-label="Back to Background" title="Back to the Background runs"
            data-id="home.background.log.back" onClick={() => nav.closeFullLog()}>
            <Icon name="chevron.left" size={16} />
            <span>Background</span>
          </button>
        </div>
      ) : space ? (
        <div class="glass-group">
          <button type="button" class="glass-btn" aria-label="Back from Space" title="Return to previous view"
            onClick={() => nav.closeSpace()}>
            <Icon name="chevron.left" size={16} />
            <span>Back</span>
          </button>
        </div>
      ) : null}
      <div class="toolbar-title">
        <h1>{title()}</h1>
        {(() => {
          const text = subtitle();
          if (!text) return null;
          const session = remote.selectedSession.value;
          const waitingTab = tab && !nav.paused.value && remote.connection.value.state === "connected" && isWaitingTab(session);
          if (waitingTab) {
            return (
              <div class="subtitle">
                <span class="subtitle-waiting"><Icon name="hourglass" size={12} />Waiting</span>
                {session?.workdir ? ` · ${abbreviatePath(session.workdir)}` : ""}
              </div>
            );
          }
          return <div class="subtitle">{text}</div>;
        })()}
      </div>
      {log ? <LogToolbar /> : space ? null : agent ? <AgentToolbar /> : tab ? <TabToolbar /> : <HomeToolbar />}
      <AgentWindowsButton />
      <InspectorToggleButton />
    </header>
  );
}

function AgentToolbar(): JSX.Element {
  const agentID = nav.openAgentID.value;
  const session = remote.selectedSession.value;
  return (
    <>
      <div class="glass-group">
        <StopButton />
        {session ? <DeliveryPicker disabled={remote.isMutating.value} /> : null}
        {agentID ? (
          <button type="button" class="glass-btn" title="Edit Specialist Agent Profile" aria-label="Edit Profile"
            onClick={() => { nav.sheet.value = { kind: "agentEditor", agentID }; }}>
            <Icon name="pencil" size={16} />
            <span>Edit</span>
          </button>
        ) : null}
      </div>
    </>
  );
}

function LogToolbar(): JSX.Element {
  return (
    <div class="glass-group">
      <button type="button" class="glass-btn" aria-label="Back to Home" title="Back to Cantrip Home's chat" onClick={() => nav.showHome("chat")}>
        <Icon name="house" size={18} />
      </button>
    </div>
  );
}

function DeliveryPicker(props: { disabled?: boolean }): JSX.Element {
  const mode = nav.deliveryMode.value;
  return (
    <MenuButton label="Delivery" class="glass-btn delivery-pill" title="Delivery: how a message reaches a working tab" disabled={props.disabled} align="end"
      entries={() => [
        { kind: "header", label: "Delivery" },
        ...DELIVERY_MODES.map((value): MenuEntry => ({
          label: DELIVERY_TITLES[value], checked: value === nav.deliveryMode.value, onSelect: () => { nav.deliveryMode.value = value; },
        })),
      ]}>
      <span>{DELIVERY_TITLES[mode]}</span>
      <Icon name="chevron.down" size={12} />
    </MenuButton>
  );
}

/** Background-run requests waiting on the user (same rule as iOS Home's header). */
export function backgroundInputCount(): number {
  const session = remote.selectedSession.value;
  if (!session?.isCantripHome) return 0;
  return session.backgroundInputCount ?? remote.homeBackground.value?.runs.filter(remote.needsInput).length ?? 0;
}

export function backgroundActiveCount(): number {
  const session = remote.selectedDetail.value ?? remote.selectedSession.value;
  return homeBackgroundActive(session as Parameters<typeof homeBackgroundActive>[0]);
}

function BackgroundButton(): JSX.Element {
  const active = backgroundActiveCount();
  const inputs = backgroundInputCount();
  const value = inputs > 0
    ? `${inputs} ${inputs === 1 ? "needs" : "need"} your input${active > 0 ? `, ${active} running` : ""}`
    : active === 0 ? "Nothing running" : `${active} running`;
  return (
    <button type="button" class="glass-btn" title={`Background tasks and scheduled runs (${shortcut("Ctrl+B")})`}
      aria-label={`Background, ${value}`} data-id="home.background" onClick={() => nav.showBackground()}>
      <Icon name="gearshape.2" size={18} class={active > 0 ? "pulse tint-active" : undefined} />
      {inputs > 0 ? <span class="badge" aria-hidden="true">?</span> : active > 0 ? <span class="badge" aria-hidden="true">{active > 9 ? "9+" : active}</span> : null}
    </button>
  );
}

/** Only while agents use Mac apps; More always has the entry. */
function AgentWindowsButton(): JSX.Element | null {
  const count = remote.agentWindowCount.value;
  if (count === 0) return null;
  return (
    <div class="glass-group">
      <button type="button" class="glass-btn" title="Mac apps agents are using in the background" aria-label={agentWindowsLabel(count)}
        data-id="home.agentWindows" onClick={() => { nav.sheet.value = { kind: "agentWindows" }; }}>
        <Icon name="macwindow.on.rectangle" size={18} class="tint-active" />
        <span class="badge" aria-hidden="true">{count}</span>
      </button>
    </div>
  );
}

function HomeToolbar(): JSX.Element {
  const session = remote.selectedSession.value;
  const chat = nav.section.value === "chat";
  return (
    <>
      <div class="glass-group">
        <BackgroundButton />
        {chat && session ? <DeliveryPicker disabled={remote.isMutating.value} /> : null}
        {chat && session ? <TerminalButton session={session} /> : null}
      </div>
      <div class="glass-group">
        <MenuButton label={nav.paused.value ? "More — agent paused" : "More"} entries={homeMoreMenu}>
          <Icon name={nav.paused.value ? "pause.circle" : "ellipsis.circle"} size={18} />
          <Icon name="chevron.down" size={12} />
        </MenuButton>
      </div>
      {!chat ? (
        <div class="glass-group">
          <button type="button" class="glass-btn" aria-label={nav.section.value === "tasks" ? "New Task" : "New Artifact"}
            title={nav.section.value === "tasks" ? "Ask Cantrip Home to track or schedule something" : "Ask Cantrip Home to create something"}
            onClick={() => nav.openChat(nav.section.value === "tasks" ? "Create a task to " : "Create a ")}>
            <Icon name="plus" size={18} />
          </button>
        </div>
      ) : null}
    </>
  );
}

function StopButton(): JSX.Element | null {
  const session = remote.selectedSession.value;
  const stopping = remote.stoppingID.value !== null && remote.stoppingID.value === session?.id;
  if (!session || (!session.isStreaming && !stopping)) return null;
  const enabled = session.isStreaming && remote.isConnected.value && !remote.isMutating.value && !stopping;
  return (
    <button type="button" class="glass-btn stop-btn" disabled={!enabled} aria-label={stopping ? "Stopping Cantrip prompt" : "Stop current Cantrip prompt"}
      title="Stops work on this tab and clears its queued prompts. Keeps the conversation."
      onClick={() => void remote.stop(session.id).catch((error) => toast(`Stop failed: ${error.message}`))}>
      {stopping ? <span class="spinner small" /> : <Icon name="stop.fill" size={12} class="filled" />}
      <span>{stopping ? "Stopping…" : "Stop"}</span>
    </button>
  );
}

function TabRunControls(): JSX.Element | null {
  const session = remote.selectedSession.value;
  const [steerOpen, setSteerOpen] = useState(false);
  const [note, setNote] = useState("");
  const [busy, setBusy] = useState(false);
  if (!session) return null;
  const disabled = !remote.isConnected.value || remote.isMutating.value || busy;
  const isPaused = session.tabPaused === true;

  const submitSteer = async () => {
    const trimmed = note.trim();
    if (!trimmed) return;
    setBusy(true);
    try {
      const summary = await remote.steerSession(session.id, trimmed);
      setNote("");
      setSteerOpen(false);
      toast(summary ?? "Steering note sent; not read yet.");
    } catch (error) {
      toast(`Steer failed: ${(error as Error).message}`);
    } finally {
      setBusy(false);
    }
  };

  const pause = async () => {
    const confirmed = await confirmDialog({
      title: `Clean Pause “${remote.tabTitle(session)}”?`,
      message: "Checkpoint current work and pause queued work.",
      confirm: "Clean Pause",
    });
    if (!confirmed) return;
    setBusy(true);
    try {
      await remote.cleanPauseSession(session.id);
      toast("Tab cleanly paused");
    } catch (error) {
      toast(`Pause failed: ${(error as Error).message}`);
    } finally {
      setBusy(false);
    }
  };

  const resume = async () => {
    setBusy(true);
    try {
      await remote.resumePausedSession(session.id);
      toast("Tab resumed");
    } catch (error) {
      toast(`Resume failed: ${(error as Error).message}`);
    } finally {
      setBusy(false);
    }
  };

  return (
    <>
      {session.supportsSandbox === true && !session.isLocalPrivate ? (
        <button
          type="button"
          class={`glass-btn sandbox-pill ${session.sandboxMode === "workspace-write-offline" ? "offline" : session.sandboxMode === "workspace-write" ? "write" : "off"}`}
          disabled={disabled}
          data-id="tab.sandbox.pill"
          title={`Seatbelt Sandbox: ${session.sandboxMode === "workspace-write" ? "Workspace Write" : session.sandboxMode === "workspace-write-offline" ? "Workspace Offline" : "Off"} — click for Tab Settings`}
          onClick={() => nav.openModelSettings(session)}
        >
          <Icon name={session.sandboxMode === "workspace-write" || session.sandboxMode === "workspace-write-offline" ? "lock.shield.fill" : "shield.slash"} size={14} />
          <span>{session.sandboxMode === "workspace-write" ? "Write" : session.sandboxMode === "workspace-write-offline" ? "Offline" : "Off"}</span>
        </button>
      ) : null}
      {isPaused ? (
        <span class="pill warning" title={session.tabPausedReason || "Tab paused"} data-id="tab.state.paused">
          <Icon name="pause.circle" size={12} />
          <span>Paused</span>
        </span>
      ) : session.isStreaming && session.steeredNote ? (
        <span class="pill accent" title={`Steered: ${session.steeredNote}`} data-id="tab.state.steered">
          <Icon name="arrow.up.circle" size={12} />
          <span>Steered</span>
        </span>
      ) : null}
      {isPaused && session.supportsCleanPause ? (
        <button type="button" class="glass-btn primary" disabled={disabled} data-id="tab.control.resume"
          title="Resume from clean pause checkpoint and unlock queued work" onClick={() => void resume()}>
          <Icon name="play" size={14} />
          <span>Resume</span>
        </button>
      ) : null}
      {session.isStreaming && session.supportsTabSteering ? (
        <button type="button" class="glass-btn" disabled={disabled} data-id="tab.control.steer"
          title="Send a steering note without stopping the work" onClick={() => setSteerOpen(true)}>
          <Icon name="arrow.up.circle" size={14} />
          <span>Steer</span>
        </button>
      ) : null}
      {session.isStreaming && session.supportsCleanPause ? (
        <button type="button" class="glass-btn" disabled={disabled} data-id="tab.control.pause"
          title="Checkpoint current work and pause queued work" onClick={() => void pause()}>
          <Icon name="pause" size={14} />
          <span>Pause</span>
        </button>
      ) : null}
      {steerOpen ? (
        <Sheet title={`Steer “${remote.tabTitle(session)}”`} onClose={() => setSteerOpen(false)} width={520} height={320}
          footer={<>
            <button type="button" class="btn" disabled={busy} onClick={() => setSteerOpen(false)}>Cancel</button>
            <button type="button" class="btn primary" disabled={busy || !note.trim()} onClick={() => void submitSteer()}>
              {busy ? "Injecting…" : "Inject"}
            </button>
          </>}>
          <div class="act-content">
            <p class="act-queue-note">The tab reads the note at its next step, or right after the current turn when its AI can't take one mid-turn. Its work carries on.</p>
            <textarea class="act-edit-textarea" value={note} autofocus
              placeholder="Give the running turn a course correction or constraint…"
              onInput={(event) => setNote((event.target as HTMLTextAreaElement).value)} />
          </div>
        </Sheet>
      ) : null}
    </>
  );
}

function TabToolbar(): JSX.Element {
  const session = remote.selectedSession.value;
  return (
    <>
      <div class="glass-group">
        <TabRunControls />
        <StopButton />
        {session ? <DeliveryPicker disabled={remote.isMutating.value} /> : null}
        <TerminalButton session={session} />
      </div>
      <div class="glass-group">
        <MenuButton label={nav.paused.value ? "Tab actions — agent paused" : "Tab actions"} entries={tabMoreMenu}>
          <Icon name={nav.paused.value ? "pause.circle" : "ellipsis.circle"} size={18} />
          <Icon name="chevron.down" size={12} />
        </MenuButton>
      </div>
    </>
  );
}

function commonEntries(): MenuEntry[] {
  const configured = remote.listed.value;
  return [
    { label: "Usage Limits", icon: "gauge.with.dots.needle.33percent", disabled: !configured, onSelect: () => { nav.sheet.value = { kind: "usage" }; } },
    { label: "Efficiency & Evals", icon: "gauge.with.dots.needle.33percent", disabled: !configured, onSelect: () => { nav.sheet.value = { kind: "efficiency" }; } },
    // Pause Agent is in Settings (Ctrl+Shift+P still toggles it); Voice Mode is on the microphone.
  ];
}

function settingsEntries(): MenuEntry[] {
  return [
    { label: "Connection Settings…", icon: "gearshape", shortcut: shortcut("Ctrl+,"), onSelect: () => bridge.openSettings() },
    { label: "Show Log File", icon: "doc.text", onSelect: () => bridge.showLog() },
  ];
}

export function homeMoreMenu(): MenuEntry[] {
  const session = remote.selectedSession.value;
  const entries: MenuEntry[] = [];
  if (session) {
    entries.push({
      label: "Model Settings…", icon: "slider.horizontal.3", shortcut: shortcut("Ctrl+;"), disabled: remote.isMutating.value,
      onSelect: () => nav.openModelSettings(session),
    });
    entries.push(...startFreshEntry(session));
  }
  entries.push(...commonEntries(), { kind: "separator" },
    { label: "New Specialist Agent…", icon: "sparkles", onSelect: () => { nav.sheet.value = { kind: "agentCreator" }; } },
    { label: "Shared Rule Library…", icon: "books.vertical", onSelect: () => { nav.sheet.value = { kind: "ruleLibrary" }; } },
    { kind: "separator" },
    { label: "GitHub Builds", icon: "hammer", onSelect: () => { nav.sheet.value = { kind: "builds" }; } },
    { label: "Cantrip Memory", icon: "brain", onSelect: () => { nav.sheet.value = { kind: "memory" }; } },
    { label: "Customize Mascot", icon: "tshirt", onSelect: () => { nav.sheet.value = { kind: "mascot" }; } },
    { kind: "header", label: "Cantrip Mac" },
    { label: "Mac Permissions & View Mac", icon: "desktopcomputer", disabled: !remote.listed.value, onSelect: () => { nav.sheet.value = { kind: "macAccess" }; } },
    { label: "Background Windows", icon: "macwindow.on.rectangle", disabled: !remote.listed.value, onSelect: () => { nav.sheet.value = { kind: "agentWindows" }; } },
    { label: "MCP Servers", icon: "point.3.connected", disabled: !remote.listed.value, onSelect: () => { nav.sheet.value = { kind: "mcpServers" }; } },
    { label: "Skills & Rules", icon: "books.vertical", disabled: !remote.listed.value, onSelect: () => { nav.sheet.value = { kind: "skills" }; } },
    { label: "Update & Rebuild Cantrip", icon: "arrow.clockwise", disabled: !remote.listed.value, onSelect: () => { nav.sheet.value = { kind: "maintenance" }; } },
    { kind: "separator" },
    ...settingsEntries());
  return entries;
}

export function tabMoreMenu(): MenuEntry[] {
  const session = remote.selectedSession.value;
  const entries: MenuEntry[] = [];
  if (session && remote.sessions.value.some((item) => item.id === session.id)) {
    entries.push(...tabActions(session), { kind: "separator" });
  }
  // A failed run's Continue sits under its error message instead.
  if (session?.canResume && !session.continuableMessageIDs?.length) {
    entries.push({
      label: "Resume", icon: "play", disabled: remote.isMutating.value || isBusy(session),
      onSelect: () => void remote.resume(session.id).catch((error) => toast(`Resume failed: ${error.message}`)),
    });
  }
  entries.push(
    ...commonEntries(),
    { kind: "separator" },
    { label: "Back to Home", icon: "house", onSelect: () => nav.showHome() },
    ...settingsEntries(),
  );
  return entries;
}
