// The Settings window (MacSettingsView.swift): Connection (saved Macs, add one, pairing links), Tools
// & sign-ins (the Mac's backends and shared MCP servers), Voice and Location, with the Mac's own settings
// (its manifest, ui/settings/MacSettings.tsx) at the top of the page with the same id and the pages only the
// Mac has (Models, Home & tabs, Memory, About) among them. Runs on the Gateway origin and storage
// partition, so voice settings and the downloaded speech model are shared with the main window.
import { render, type JSX } from "preact";
import { useEffect, useRef, useState } from "preact/hooks";
import "./styles/app.css";
import "./settings.css";
import { Icon } from "./ui/icons";
import { APIError } from "./api/client";
import type { BackendsAction, BackendsSnapshot, GitHubAuth, MCPSnapshot, SettingsManifest, SettingsRequest, SettingsSection } from "./api/types";
import { githubPresentation, githubSignInWaiting } from "./ui/sheets/sheetLogic";
import { ConfirmLayer, confirmDialog, FormRow, FormSection, MenuLayer, openMenu, Spinner, ToastLayer } from "./ui/kit";
import { BackendStatusList, type BackendsTransport } from "./ui/sheets/BackendStatusList";
import { HooksList, type HooksSnapshot, type HooksTransport } from "./ui/sheets/HooksList";
import { MCPServerList, type MCPTransport } from "./ui/sheets/MCPServerList";
import { VoiceSettingsPanel } from "./ui/voice/VoiceControls";
import { forgetFix, PRECISE_KEY, readFlag, readPosition, SHARE_KEY, writeFlag } from "./state/location";
import { ClusterApprovalLayer } from "./ui/settings/ClusterApproval";
import { DeviceSettingsPage, freshSection, MacSettingsBanner, MacSettingsProjectedList, MacSettingsSectionPage, useMacSettings, type MacSettingsTransport } from "./ui/settings/MacSettings";
import { isEditableTarget, normalizeManifest, settingsBackKey, type SettingsRevisionInfo } from "./ui/settings/macSettingsLogic";
import {
  backendSectionID, BACKEND_SECTION_IDS, filterSettingsDestinations, partitionWindowsBackends, projectSettingsManifest,
  restoreSettingsDestination, saveSettingsDestination, scopeLabel, searchSettings, SETTINGS_DESTINATIONS,
  type SettingsDestinationID, type SettingsSearchHit,
} from "./ui/settings/settingsProjection";

interface SavedMac {
  id: string;
  name: string;
  customName: string;
  url: string;
  directAddress: string;
  fallbackURL?: string;
  hasAccessToken?: boolean;
  tailscaleOnly: boolean;
  routes: string[];
  tokenSuffix: string;
  isLocal?: boolean;
}

interface Status { connected: boolean; route: string; message: string; server: string; isLocal?: boolean; isFallback?: boolean }

interface State {
  servers: SavedMac[];
  selectedID: string | null;
  unreadable: number;
  status: Status;
  version: string;
  platform: string;
  link?: string | null;
  notice?: string | null;
  /** From the main window's last tab-list poll; null until it has polled the selected Mac. */
  macSettings?: SettingsRevisionInfo | null;
}

interface Check { route: string; ok: boolean; message: string; milliseconds: number }

interface Form {
  name: string;
  url: string;
  directAddress: string;
  fallbackURL: string;
  cfAccessClientId: string;
  cfAccessClientSecret: string;
  tailscaleOnly: boolean;
  token: string;
}

interface HostReply { status: number; body?: unknown; error?: string }

interface ServerReachabilityUpdate { id: string; online: boolean; route?: string }

interface SettingsBridge {
  state(): Promise<State>;
  parseLink(link: string): Promise<{ server: { name: string; url: string; directAddress: string; fallbackURL?: string; tailscaleOnly: boolean }; token: string } | { error: string }>;
  test(form: Form & { id?: string }): Promise<{ checks: Check[] } | { error: string }>;
  probeServers(): Promise<Record<string, { online: boolean; route?: string }>>;
  add(form: Form): Promise<{ checks?: Check[]; saved?: boolean; selected?: boolean; error?: string }>;
  updateFallback(input: {
    id: string;
    fallbackURL: string;
    cfAccessClientId?: string;
    cfAccessClientSecret?: string;
    clearAccessToken?: boolean;
  }): Promise<{ ok?: boolean; state?: State; error?: string }>;
  select(id: string): Promise<State | { error: string }>;
  remove(id: string): Promise<State | { error: string }>;
  openLog(): Promise<void>;
  /** GET or POST /api/v1/mcp through the main process, which checks the request and adds the token. */
  mcp(request: { method: "GET" } | { method: "POST"; body: Record<string, unknown> }): Promise<HostReply>;
  /** GET or POST /api/v1/backends the same way (check, signIn, submitSignInCode, cancelSignIn, update). */
  backends(request: { method: "GET" } | { method: "POST"; body: BackendsAction }): Promise<HostReply>;
  /** GET or POST /api/v1/hooks through the main process (toggle, trust/revoke repo, dry-run test, logs). */
  hooks(request: { method: "GET" } | { method: "POST"; body: Record<string, unknown> }): Promise<HostReply>;
  /** GET or POST /api/v1/settings the same way. A replaced pairing token is saved by the app and never comes here. */
  settings(request: ({ method: "GET" } | { method: "POST"; body: SettingsRequest }) & { device?: string }): Promise<HostReply>;
  /** Runs GitHub's device sign-in in Cantrip Home, in the main window. */
  githubSignIn(): Promise<{ ok?: boolean; error?: string }>;
  openExternal(url: string): void;
  onStatus(callback: (status: Status) => void): void;
  onServers(callback: (state: State) => void): void;
  onServerReachability(callback: (update: ServerReachabilityUpdate) => void): () => void;
  onLink(callback: (link: string) => void): void;
  /** The Mac's settings revision moved (or the selected Mac changed: null). */
  onSettingsRevision(callback: (info: SettingsRevisionInfo | null) => void): void;
  /** The mouse's back button, which Windows sends the window as an app command. */
  onBack(callback: () => void): void;
}

declare global {
  interface Window { gatewaySettings: SettingsBridge }
}

const settings = window.gatewaySettings;
const emptyForm: Form = {
  name: "",
  url: "",
  directAddress: "",
  fallbackURL: "",
  cfAccessClientId: "",
  cfAccessClientSecret: "",
  tailscaleOnly: false,
  token: "",
};

async function hostBody<T>(pending: Promise<HostReply>): Promise<T> {
  const reply = await pending;
  if (reply.status >= 300 || reply.error !== undefined) {
    throw Object.assign(new Error(reply.error ?? `The Mac answered with HTTP ${reply.status}.`), { status: reply.status });
  }
  return reply.body as T;
}

const mcpTransport: MCPTransport = {
  load: () => hostBody<MCPSnapshot>(settings.mcp({ method: "GET" })),
  act: (body) => hostBody<MCPSnapshot>(settings.mcp({ method: "POST", body })),
};

const backendsTransport: BackendsTransport = {
  load: () => hostBody<BackendsSnapshot>(settings.backends({ method: "GET" })),
  act: (body) => hostBody<BackendsSnapshot>(settings.backends({ method: "POST", body })),
  openLink: (url) => settings.openExternal(url),
};

const hooksTransport: HooksTransport = {
  load: () => hostBody<HooksSnapshot>(settings.hooks({ method: "GET" })),
  act: (body) => hostBody<HooksSnapshot>(settings.hooks({ method: "POST", body })),
};

/** A settings reply as the Mac's manifest; a refusal keeps its status and JSON (409 `settings`, 422 `fields`). */
async function manifestBody(pending: Promise<HostReply>): Promise<SettingsManifest> {
  const reply = await pending;
  if (reply.status >= 300 || reply.error !== undefined) {
    throw new APIError(reply.error ?? `The Mac answered with HTTP ${reply.status}.`, reply.status, reply.body);
  }
  const manifest = normalizeManifest(reply.body);
  if (!manifest) throw new APIError("The Mac sent settings this version of Cantrip Gateway can't read.", reply.status);
  return manifest;
}

const macSettingsTransport: MacSettingsTransport = {
  load: () => manifestBody(settings.settings({ method: "GET" })),
  send: (body) => manifestBody(settings.settings({ method: "POST", body })),
  openLink: (url) => settings.openExternal(url),
};

/** Another cluster member's own settings, read and changed through this one. */
function deviceSettingsTransport(device: string): MacSettingsTransport {
  return {
    load: () => manifestBody(settings.settings({ method: "GET", device })),
    send: (body) => manifestBody(settings.settings({ method: "POST", body, device })),
    openLink: (url) => settings.openExternal(url),
  };
}

function SettingsApp(): JSX.Element {
  const [tab, setTab] = useState<SettingsDestinationID>(() => restoreSettingsDestination(localStorage));
  const [state, setState] = useState<State | null>(null);
  const [notice, setNotice] = useState<string | null>(null);
  const [link, setLink] = useState<string | null>(null);
  const [polled, setPolled] = useState<SettingsRevisionInfo | null>(null);
  const [searchQuery, setSearchQuery] = useState("");
  const [highlightedFieldKey, setHighlightedFieldKey] = useState<string | null>(null);
  const [advancedOpen, setAdvancedOpen] = useState<Record<string, boolean>>({});
  const [backendsSnapshot, setBackendsSnapshot] = useState<BackendsSnapshot | null>(null);
  /** A `link` section open as its own page, with a back button (Windows has no swipe back). */
  const [opened, setOpened] = useState<SettingsSection | null>(null);
  const tabList = useRef<HTMLElement>(null);
  const backButton = useRef<HTMLButtonElement>(null);
  const goBackRef = useRef<(() => void) | null>(null);

  useEffect(() => {
    void settings.state().then((value) => {
      setState(value);
      setPolled((current) => current ?? value.macSettings ?? null);
      if (value.notice) setNotice(value.notice);
      if (value.link) setLink(value.link);
    });
    settings.onServers((value) => setState((previous) => ({ ...previous, ...value })));
    settings.onStatus((status) => setState((previous) => (previous ? { ...previous, status } : previous)));
    settings.onLink((value) => { setTab("devices"); setLink(value); });
    settings.onSettingsRevision((info) => setPolled(info));
    settings.onBack(() => goBackRef.current?.());
    document.documentElement.classList.add(`platform-${navigator.userAgent.includes("Windows") ? "win32" : "darwin"}`);
  }, []);

  const mac = useMacSettings(macSettingsTransport, {
    server: state?.selectedID ?? null, polled, connected: state?.status.connected ?? false,
    openDevice: (field) => open({ id: `device/${field.device}`, title: field.label, fields: [] }),
  });
  const macName = mac.manifest?.mac || state?.status.server || "your Mac";
  const projected = projectSettingsManifest(mac.manifest, mac.values, { filterVisible: true });
  const current = SETTINGS_DESTINATIONS.find((item) => item.id === tab) ?? SETTINGS_DESTINATIONS[0];
  const currentBucket = projected[current.id];
  const unavailableBackendIDs = new Set(
    partitionWindowsBackends(backendsSnapshot?.backends ?? []).unavailable.map((b) => backendSectionID(b.id)),
  );
  const matchingDestinations = filterSettingsDestinations(searchQuery);
  const searchHits = searchSettings(searchQuery, mac.manifest, mac.values, macName, unavailableBackendIDs);

  const choose = (id: SettingsDestinationID, focus = false) => {
    setTab(id);
    saveSettingsDestination(id, localStorage);
    setOpened(null);
    setHighlightedFieldKey(null);
    if (focus) requestAnimationFrame(() => tabList.current?.querySelector<HTMLElement>(`[data-tab="${id}"]`)?.focus());
  };

  const selectSearchHit = (hit: SettingsSearchHit) => {
    setTab(hit.destination);
    saveSettingsDestination(hit.destination, localStorage);
    setSearchQuery("");
    setHighlightedFieldKey(hit.fieldKey ?? null);
    if (hit.isAdvanced) {
      setAdvancedOpen((prev) => ({ ...prev, [hit.destination]: true }));
    }
    if (hit.openUnavailableBackends) {
      setAdvancedOpen((prev) => ({ ...prev, "models-unavailable": true }));
    }
    if (hit.sectionID && mac.manifest) {
      const targetBucket = projected[hit.destination];
      const found = [...targetBucket.primary, ...targetBucket.advanced].find((s) => s.wireSectionID === hit.sectionID);
      setOpened(found?.section ?? null);
    } else {
      setOpened(null);
    }
  };

  const onTabKey = (event: KeyboardEvent) => {
    if (event.altKey) return;
    const index = SETTINGS_DESTINATIONS.findIndex((item) => item.id === current.id);
    const next = event.key === "ArrowDown" || event.key === "ArrowRight" ? index + 1
      : event.key === "ArrowUp" || event.key === "ArrowLeft" ? index - 1
      : event.key === "Home" ? 0 : event.key === "End" ? SETTINGS_DESTINATIONS.length - 1 : null;
    if (next === null) return;
    event.preventDefault();
    choose(SETTINGS_DESTINATIONS[(next + SETTINGS_DESTINATIONS.length) % SETTINGS_DESTINATIONS.length].id, true);
  };

  const open = (item: SettingsSection) => {
    setOpened(item);
    requestAnimationFrame(() => backButton.current?.focus());
  };
  const lastBack = useRef(0);
  const goBack = () => {
    if (!opened || Date.now() - lastBack.current < 400) return;
    lastBack.current = Date.now();
    const row = opened.id;
    setOpened(null);
    requestAnimationFrame(() => document.querySelector<HTMLElement>(`[data-section-row="${CSS.escape(row)}"]`)?.focus());
  };
  goBackRef.current = opened ? goBack : null;
  useEffect(() => {
    if (!opened) return;
    const onKey = (event: KeyboardEvent) => {
      const target = event.target instanceof HTMLElement ? event.target : null;
      const action = settingsBackKey({
        key: event.key, altKey: event.altKey, ctrlKey: event.ctrlKey, metaKey: event.metaKey, shiftKey: event.shiftKey,
        defaultPrevented: event.defaultPrevented, editable: isEditableTarget(target as HTMLInputElement | null),
      });
      if (action === "back") { event.preventDefault(); goBack(); }
      else if (action === "endEdit") { event.preventDefault(); target?.blur(); }
    };
    const onMouse = (event: MouseEvent) => {
      if (event.button === 3) { event.preventDefault(); goBack(); }
    };
    window.addEventListener("keydown", onKey);
    window.addEventListener("mouseup", onMouse);
    return () => {
      window.removeEventListener("keydown", onKey);
      window.removeEventListener("mouseup", onMouse);
    };
  }, [opened?.id]);

  // Ready vs "Add another backend…" partitioning on Models
  const modelPrimarySections = current.id === "models"
    ? currentBucket.primary.filter((s) => !(BACKEND_SECTION_IDS.has(s.wireSectionID) && unavailableBackendIDs.has(s.wireSectionID)))
    : currentBucket.primary;
  const modelUnavailableSections = current.id === "models"
    ? currentBucket.primary.filter((s) => BACKEND_SECTION_IDS.has(s.wireSectionID) && unavailableBackendIDs.has(s.wireSectionID))
    : [];

  const toProjectedItems = (items: typeof currentBucket.primary, includeScope: boolean) =>
    items.map((item) => ({
      id: item.id,
      section: item.section,
      scopeLabel: item.section.scopeLabel ?? (includeScope ? scopeLabel(item.scope, macName) : undefined),
      warningScope: item.scope === "allPairedDevices" && !item.section.scopeLabel,
    }));

  const isMixedScope = current.id === "general" || current.id === "voice" || current.id === "devices" || current.id === "privacy";

  return (
    <div class="settings-window">
      <header class="settings-titlebar">
        <div class="settings-title">{opened ? opened.title : current.title}</div>
      </header>
      <div class="settings-shell">
        <aside class="settings-sidebar" aria-label="Settings navigation">
          <div class="settings-search-wrap">
            <input
              type="search"
              class="text-field settings-search-input"
              placeholder="Search settings"
              aria-label="Search settings"
              value={searchQuery}
              onInput={(event) => setSearchQuery((event.target as HTMLInputElement).value)}
            />
          </div>
          {searchQuery.trim() ? (
            <div class="settings-search-results" role="list" aria-label="Search results">
              {matchingDestinations.length === 0 && searchHits.length === 0 ? (
                <p class="caption muted settings-search-empty">No settings match "{searchQuery}".</p>
              ) : (
                <>
                  {matchingDestinations.map((dest) => (
                    <button key={`dest-${dest.id}`} type="button" class="settings-search-hit"
                      onClick={() => { setSearchQuery(""); choose(dest.id); }}>
                      <div class="row between gap-sm">
                        <span class="label truncate">{dest.title}</span>
                        <span class="caption muted">Category</span>
                      </div>
                      <div class="caption muted truncate">{dest.summary}</div>
                    </button>
                  ))}
                  {searchHits.map((hit) => (
                    <button key={hit.id} type="button" class="settings-search-hit" onClick={() => selectSearchHit(hit)}>
                      <div class="row between gap-sm">
                        <span class="label truncate">{hit.title}</span>
                        <span class="caption muted">{SETTINGS_DESTINATIONS.find((d) => d.id === hit.destination)?.title}</span>
                      </div>
                      <div class={`caption ${hit.prerequisiteHint ? "warning" : "muted"} truncate`}>{hit.subtitle}</div>
                      <div class="caption muted">{hit.scopeLabel}</div>
                    </button>
                  ))}
                </>
              )}
            </div>
          ) : (
            <nav ref={tabList} class="settings-nav" role="tablist" aria-orientation="vertical" aria-label="Settings" onKeyDown={onTabKey}>
              {SETTINGS_DESTINATIONS.map((item) => (
                <button key={item.id} type="button" role="tab" id={`settings-tab-${item.id}`} data-tab={item.id}
                  class="settings-nav-item" aria-selected={item.id === current.id} aria-controls="settings-panel"
                  tabIndex={item.id === current.id ? 0 : -1} onClick={() => choose(item.id)}>
                  <Icon name={item.icon} size={18} />
                  <span class="settings-nav-text">
                    <span class="settings-nav-title">{item.title}</span>
                  </span>
                </button>
              ))}
            </nav>
          )}
        </aside>
        <div class="settings-body" role="tabpanel" id="settings-panel" aria-labelledby={`settings-tab-${current.id}`}>
          <MacSettingsBanner model={mac} showLoadError={current.id === "devices"} />
          {opened ? (
            <>
              <div class="settings-back-row">
                <button ref={backButton} type="button" class="btn plain settings-back" aria-label={`Back to ${current.title}`}
                  title={`Back to ${current.title} (Alt+Left)`} onClick={goBack}>
                  <Icon name="chevron.left" size={14} />
                  <span aria-hidden="true">{current.title}</span>
                </button>
              </div>
              {opened.id.startsWith("device/")
                ? <DeviceSettingsPage key={opened.id} transport={deviceSettingsTransport(opened.id.slice("device/".length))} device={opened.id} title={opened.title} connected={state?.status.connected ?? false} />
                : <MacSettingsSectionPage key={opened.id} model={mac} section={freshSection(mac.manifest, opened)} />}
            </>
          ) : (
            <>
              {current.id === "general" ? (
                <>
                  <PauseAgent />
                  <MacSettingsProjectedList
                    model={mac}
                    sections={toProjectedItems(currentBucket.primary, true)}
                    onOpen={open}
                    highlightedFieldKey={highlightedFieldKey}
                  />
                  {state ? (
                    <FormSection header={`About · ${scopeLabel("thisDevice", macName)}`}>
                      <FormRow label="App version"><span class="muted">{state.version}</span></FormRow>
                      <FormRow label="Diagnostic log">
                        <button type="button" class="btn" onClick={() => settings.openLog()}>Open Log Folder</button>
                      </FormRow>
                    </FormSection>
                  ) : null}
                </>
              ) : null}

              {current.id === "models" ? (
                <>
                  {state?.selectedID ? (
                    <FormSection header={`Usage Limits · ${scopeLabel("allTabs", macName)}`}>
                      <FormRow label="Plan quotas & resets">
                        <span class="caption muted">View Copilot, Claude, Codex, and Antigravity plan limits in the main toolbar’s Usage Limits sheet or menu (⌘U).</span>
                      </FormRow>
                    </FormSection>
                  ) : null}
                  <MacSettingsProjectedList
                    model={mac}
                    sections={toProjectedItems(modelPrimarySections, false)}
                    onOpen={open}
                    highlightedFieldKey={highlightedFieldKey}
                  />
                  {state?.selectedID ? (
                    <BackendStatusList transport={backendsTransport} onSnapshot={setBackendsSnapshot} />
                  ) : (
                    <p class="callout muted">Pair a Mac on Devices first to manage backends and models.</p>
                  )}
                  {modelUnavailableSections.length > 0 ? (
                    <details class="settings-advanced" open={Boolean(advancedOpen["models-unavailable"])}
                      onToggle={(e) => setAdvancedOpen((prev) => ({ ...prev, "models-unavailable": (e.target as HTMLDetailsElement).open }))}>
                      <summary class="settings-advanced-summary">
                        Add another backend… ({modelUnavailableSections.length})
                      </summary>
                      <MacSettingsProjectedList
                        model={mac}
                        sections={toProjectedItems(modelUnavailableSections, false)}
                        onOpen={open}
                        highlightedFieldKey={highlightedFieldKey}
                      />
                    </details>
                  ) : null}
                </>
              ) : null}

              {current.id === "workspace" ? (
                <>
                  <MacSettingsProjectedList
                    model={mac}
                    sections={toProjectedItems(currentBucket.primary, false)}
                    onOpen={open}
                    highlightedFieldKey={highlightedFieldKey}
                  />
                  <FormSection footer="Spotlight document RAG and Calendar context toggles live in Privacy & Safety so personal-data permissions stay in one place.">
                    <FormRow label="Personal context permissions">
                      <button type="button" class="btn" onClick={() => choose("privacy")}>Open Privacy & Safety</button>
                    </FormRow>
                  </FormSection>
                </>
              ) : null}

              {current.id === "tools" ? (
                <>
                  <MacSettingsProjectedList
                    model={mac}
                    sections={toProjectedItems(currentBucket.primary, false)}
                    onOpen={open}
                    highlightedFieldKey={highlightedFieldKey}
                  />
                  {state?.selectedID ? (
                    <>
                      <GitHubSignIn github={backendsSnapshot?.github} loaded={backendsSnapshot !== null} />
                      <MCPServerList transport={mcpTransport} />
                    </>
                  ) : (
                    <p class="callout muted">Pair a Mac on Devices first.</p>
                  )}
                </>
              ) : null}

              {current.id === "voice" ? (
                <>
                  <MacSettingsProjectedList
                    model={mac}
                    sections={toProjectedItems(currentBucket.primary, true)}
                    onOpen={open}
                    highlightedFieldKey={highlightedFieldKey}
                  />
                  <VoiceSettingsPanel />
                </>
              ) : null}

              {current.id === "devices" ? (
                <>
                  {state ? <Connection state={state} setState={setState} notice={notice} link={link} clearLink={() => setLink(null)} /> : <Spinner />}
                  <MacSettingsProjectedList
                    model={mac}
                    sections={toProjectedItems(currentBucket.primary, true)}
                    onOpen={open}
                    highlightedFieldKey={highlightedFieldKey}
                  />
                </>
              ) : null}

              {current.id === "privacy" ? (
                <>
                  <LocationSettings />
                  <MacSettingsProjectedList
                    model={mac}
                    sections={toProjectedItems(currentBucket.primary, true)}
                    onOpen={open}
                    highlightedFieldKey={highlightedFieldKey}
                  />
                  <FormSection
                    header={`Network & Pairing Security · ${scopeLabel("allPairedDevices", macName)}`}
                    footer="QR pairing codes use 5-minute single-use tickets. Manage Remote Control, LAN ports, ticket revocation, and token rotation in Devices."
                  >
                    <FormRow label="LAN listener & pairing revocation">
                      <button type="button" class="btn" onClick={() => choose("devices")}>Manage in Devices</button>
                    </FormRow>
                  </FormSection>
                </>
              ) : null}

              {currentBucket.advanced.length > 0
                || (current.id === "tools" && Boolean(state?.selectedID))
                || current.id === "privacy" ? (
                <details
                  class="settings-advanced"
                  open={Boolean(advancedOpen[current.id])}
                  onToggle={(event) => {
                    const isOpen = (event.target as HTMLDetailsElement).open;
                    setAdvancedOpen((prev) => ({ ...prev, [current.id]: isOpen }));
                  }}
                >
                  <summary class="settings-advanced-summary">Advanced</summary>
                  {current.id === "tools" && state?.selectedID ? <HooksList transport={hooksTransport} /> : null}
                  {current.id === "privacy" ? (
                    <FormSection
                      header={`Verified Seatbelt Sandbox · ${scopeLabel("allTabs", macName)}`}
                      footer="Per-tab macOS Seatbelt sandboxing defaults to Off globally and is opted in per tab or project folder; Agent Policy and Privacy Gate enforce every tool call and cloud route."
                    >
                      <FormRow label="Seatbelt Sandbox">
                        <span class="caption muted">Configure per-tab Seatbelt mode from any tab's Settings sheet, or edit rules on your Mac.</span>
                      </FormRow>
                    </FormSection>
                  ) : null}
                  <MacSettingsProjectedList
                    model={mac}
                    sections={toProjectedItems(currentBucket.advanced, isMixedScope)}
                    onOpen={open}
                    highlightedFieldKey={highlightedFieldKey}
                  />
                </details>
              ) : null}
            </>
          )}
        </div>
      </div>
      <MenuLayer />
      <ConfirmLayer />
      <ClusterApprovalLayer />
      <ToastLayer />
    </div>
  );
}

/** Pause Agent (the main window's "hermes.paused", shared through this window's storage). */
function PauseAgent(): JSX.Element {
  const read = (): boolean => { try { return JSON.parse(localStorage.getItem("hermes.paused") ?? "false") === true; } catch { return false; } };
  const [paused, setPaused] = useState(read);
  useEffect(() => {
    const follow = (event: StorageEvent) => { if (event.key === "hermes.paused") setPaused(read()); };
    addEventListener("storage", follow);
    return () => removeEventListener("storage", follow);
  }, []);
  const set = (value: boolean) => {
    localStorage.setItem("hermes.paused", JSON.stringify(value));
    setPaused(value);
  };
  return (
    <FormSection footer={paused ? "Paused. This PC sends nothing until you turn this off or click Resume in chat."
      : "Stops every request from this PC, on every tab, until you turn it off (Ctrl+Shift+P)."}>
      <FormRow label="Pause Agent">
        <input type="checkbox" class="switch" checked={paused} aria-label="Pause Agent"
          onChange={(event) => set((event.target as HTMLInputElement).checked)} />
      </FormRow>
    </FormSection>
  );
}

/** Location (off by default): the main window sends this PC's location with each message while it's on. */
function LocationSettings(): JSX.Element {
  const [share, setShare] = useState(() => readFlag(SHARE_KEY));
  const [precise, setPrecise] = useState(() => readFlag(PRECISE_KEY));
  const [status, setStatus] = useState<string | null>(null);
  const check = (precision: boolean) => {
    setStatus("Finding this PC's location…");
    void readPosition(precision).then((reading) => setStatus("fix" in reading
      ? `Found${precision ? "" : "; it's sent rounded to about 1 km"}. Your Mac names the place in each reply.`
      : reading.error));
  };
  useEffect(() => { if (share) check(precise); }, []);
  const setSharing = (value: boolean) => {
    writeFlag(SHARE_KEY, value);
    forgetFix();
    setShare(value);
    if (value) check(precise); else setStatus("Off. Weather uses the Mac's location; Cantrip asks where you are for anything near you.");
  };
  const setPrecision = (value: boolean) => {
    writeFlag(PRECISE_KEY, value);
    forgetFix();
    setPrecise(value);
    if (share) check(value);
  };
  return (
    <FormSection footer={`Off by default. While on, each message you send includes this PC's location, rounded to about 1 km unless Precise location is on, and its time zone, so weather and "near me" answers are for where you are. It comes from the Windows Location service only while Cantrip Gateway is open, goes only to your Mac over the paired connection, and isn't saved in Cantrip's memory. While off, weather uses the Mac's location, and Cantrip asks where you are before it looks for food, rides or places near you.`}>
      <FormRow label="Share location with messages">
        <input type="checkbox" class="switch" checked={share} aria-label="Share location with messages"
          onChange={(event) => setSharing((event.target as HTMLInputElement).checked)} />
      </FormRow>
      <FormRow label="Precise location">
        <input type="checkbox" class="switch" checked={precise} disabled={!share} aria-label="Precise location"
          onChange={(event) => setPrecision((event.target as HTMLInputElement).checked)} />
      </FormRow>
      {status ? <FormRow><span class="callout muted" role="status" aria-live="polite">{status}</span></FormRow> : null}
    </FormSection>
  );
}

/** Tools & sign-ins: the Mac's backends, its GitHub sign-in (from the same backends poll) and MCP servers. */
function ToolsPage(): JSX.Element {
  const [backends, setBackends] = useState<BackendsSnapshot | null>(null);
  return (
    <>
      <BackendStatusList transport={backendsTransport} onSnapshot={setBackends} />
      <GitHubSignIn github={backends?.github} loaded={backends !== null} />
      <HooksList transport={hooksTransport} />
      <MCPServerList transport={mcpTransport} />
    </>
  );
}

/** GitHub on the Mac: who's signed in there, and Sign In, which runs GitHub's device sign-in in Cantrip Home,
 * whose chat shows the code. */
function GitHubSignIn(props: { github: GitHubAuth | undefined; loaded: boolean }): JSX.Element {
  const [startedAt, setStartedAt] = useState<number | null>(null);
  const [error, setError] = useState<string | null>(null);
  const shown = githubPresentation(props.github, props.loaded);
  const waiting = githubSignInWaiting(startedAt, props.github?.checkedAt);
  const detail = waiting ? "Started in Cantrip Home: its chat shows GitHub's code." : shown.detail;
  const signIn = () => void settings.githubSignIn().then((reply) => {
    setError(reply.error ?? null);
    if (!reply.error) setStartedAt(Date.now());
  });
  return (
    <FormSection header="Sign-ins" footer="Signs the Mac's GitHub CLI in to github.com with GitHub's device sign-in, for pushes, pull requests and GitHub Builds in every backend. It runs in Cantrip Home, whose chat shows a code to enter at github.com/login/device; no password goes through Cantrip.">
      <FormRow label="GitHub on your Mac">
        <button type="button" class={shown.prominent || waiting ? "btn" : "btn plain"} disabled={!waiting && !shown.buttonEnabled}
          onClick={signIn}>{shown.button}</button>
      </FormRow>
      <FormRow>
        <span class={waiting || !shown.warning ? "callout muted" : "alert-text"} role="status" aria-live="polite"
          data-testid="github-status">{detail}</span>
      </FormRow>
      {error ? <FormRow><span class="alert-text" role="alert"><Icon name="exclamationmark.triangle" size={14} />{error}</span></FormRow> : null}
    </FormSection>
  );
}

function Connection(props: { state: State; setState: (state: State) => void; notice: string | null; link: string | null; clearLink: () => void }): JSX.Element {
  const { state } = props;
  const selected = state.servers.find((server) => server.id === state.selectedID) ?? null;
  const status = state.status;
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [selecting, setSelecting] = useState<string | null>(null);
  const [editingFallbackID, setEditingFallbackID] = useState<string | null>(null);
  const [reachability, setReachability] = useState<Record<string, { online: boolean; route?: string }>>({});
  const serverKey = `${state.selectedID ?? ""}:${state.servers.map((s) => s.id).join(",")}`;

  useEffect(() => settings.onServerReachability((update) => {
    setReachability((prev) => ({ ...prev, [update.id]: { online: update.online, route: update.route } }));
  }), []);

  useEffect(() => {
    let active = true;
    void settings.probeServers().then((results) => {
      if (active) setReachability((prev) => ({ ...prev, ...results }));
    }).catch(() => { /* best effort */ });
    return () => { active = false; };
  }, [serverKey]);
  return (
    <>
      <FormSection>
        <FormRow class="stack">
          <div class="row headline"><Icon name="antenna.radiowaves.left.and.right" />Connect to Cantrip</div>
          <p class="callout muted settings-p">
            Host sessions locally on This PC or connect to paired Cantrip hosts. For remote hosts, Cantrip tries the
            encrypted LAN address first, then the primary HTTPS (Tailscale) URL, then an optional Fallback HTTPS URL
            (with optional Cloudflare Access Service Token), and promotes back automatically when a faster route returns.
          </p>
        </FormRow>
        <FormRow>
          <span class={`dot ${status.connected && selected ? "green" : "gray"}`} />
          <span class="callout grow" role="status">
            {!selected ? "No Mac selected" : status.connected ? `Connected to ${selected.name} · ${status.route}` : status.message ? `Can't reach ${selected.name}: ${status.message}` : `Connecting to ${selected.name}…`}
          </span>
        </FormRow>
      </FormSection>
      <PauseAgent />
      {props.notice ? <p class="callout settings-notice" role="status">{props.notice}</p> : null}

      <section class="form-section">
        <div class="form-header plain">Cantrip Remote Servers</div>
        <div class="form-group">
          {!state.servers.length ? <FormRow><span class="muted">No saved Macs</span></FormRow> : null}
          {state.servers.map((server) => {
            const isSelected = server.id === state.selectedID;
            const isOnline = server.isLocal === true || (isSelected ? status.connected : reachability[server.id]?.online === true);
            const statusText = isSelected
              ? (status.connected ? "Connected" : "Selected")
              : isOnline ? (server.isLocal ? "Ready locally" : "Online") : null;
            const remove = async () => {
              if (server.isLocal) return;
              const ok = await confirmDialog({
                title: "Remove server?", confirm: `Remove ${server.name}`, destructive: true,
                message: "Only this saved configuration and its credential will be removed. An active connection to it will disconnect.",
              });
              if (!ok) return;
              const result = await settings.remove(server.id);
              if ("error" in result) setError(result.error); else { setError(null); props.setState({ ...state, ...result }); }
            };
            const editingFallback = editingFallbackID === server.id;
            return (
              <div key={server.id} class="server-entry">
                <div class="form-row server-row">
                  <button type="button" class="server-select" aria-pressed={isSelected} disabled={busy || selecting !== null}
                    title={isSelected ? "Selected" : `Connect to ${server.name}`}
                    onContextMenu={(event) => {
                      if (server.isLocal) return;
                      event.preventDefault();
                      openMenu({ x: event.clientX, y: event.clientY }, [
                        { label: "Edit Fallback Remote & Access…", icon: "link", onSelect: () => setEditingFallbackID(editingFallback ? null : server.id) },
                        { kind: "separator" },
                        { label: "Remove Server", icon: "trash", destructive: true, onSelect: () => void remove() },
                      ]);
                    }}
                    onClick={async () => {
                      if (isSelected) return;
                      setSelecting(server.id);
                      setError(null);
                      const result = await settings.select(server.id);
                      setSelecting(null);
                      if ("error" in result) setError(result.error); else props.setState({ ...state, ...result });
                    }}>
                    <span class={`dot ${isOnline ? "green" : "gray"}`} aria-label={isOnline ? "Online" : "Offline"} />
                    <Icon name={server.isLocal ? "desktopcomputer" : "server"} class="accent" size={20} />
                    <span class="grow col" style={{ gap: "2px" }}>
                      <span>{server.name}</span>
                      <span class="caption muted">{server.routes.join(" · ") || "No route"}</span>
                      <span class="row" style={{ gap: "6px" }}>
                        {statusText ? <span class={`caption ${isOnline ? "accent" : "muted"}`}>{statusText}</span> : null}
                        {!server.isLocal && server.fallbackURL ? (
                          <span class="caption muted">· Fallback{server.hasAccessToken ? " (Access Token)" : ""}</span>
                        ) : null}
                      </span>
                    </span>
                    {selecting === server.id ? <Spinner size="small" /> : isSelected ? <Icon name="checkmark.circle" class="accent" size={18} /> : null}
                  </button>
                  {!server.isLocal ? (
                    <div class="row" style={{ gap: "2px" }}>
                      <button type="button" class="icon-btn" aria-label={`Edit fallback remote for ${server.name}`}
                        title="Edit Fallback Remote & Access" disabled={busy || selecting !== null}
                        onClick={() => setEditingFallbackID(editingFallback ? null : server.id)}>
                        <Icon name="link" size={14} />
                      </button>
                      <button type="button" class="icon-btn" aria-label={`Remove ${server.name}`} title="Remove Server" disabled={busy || selecting !== null} onClick={() => void remove()}>
                        <Icon name="trash" size={14} />
                      </button>
                    </div>
                  ) : null}
                </div>
                {editingFallback && !server.isLocal ? (
                  <FallbackEditor
                    server={server}
                    busy={busy}
                    setBusy={setBusy}
                    onSaved={(next) => { props.setState({ ...state, ...next }); setEditingFallbackID(null); }}
                    onCancel={() => setEditingFallbackID(null)}
                  />
                ) : null}
              </div>
            );
          })}
          {state.unreadable ? (
            <FormRow><span class="alert-text"><Icon name="exclamationmark.triangle" size={14} />{state.unreadable === 1 ? "One saved Mac" : `${state.unreadable} saved Macs`} can't be read on this Windows account. Add it again.</span></FormRow>
          ) : null}
          {error ? <FormRow><span class="alert-text" role="alert"><Icon name="exclamationmark.triangle" size={14} />{error}</span></FormRow> : null}
        </div>
        <div class="form-footer">Click a saved Mac to connect. One Mac is selected at a time. Right-click or use the trash button to remove a configuration; this does not delete work on the Mac.</div>
      </section>

      <AddServer busy={busy} setBusy={setBusy} link={props.link} clearLink={props.clearLink} />

      <FormSection header="This PC" footer={`Cantrip Gateway for Windows ${state.version}. The log records routes and errors only, never tokens or messages.`}>
        <FormRow label="Log file"><button type="button" class="btn" onClick={() => void settings.openLog()}>Show Log File</button></FormRow>
        <FormRow label="Help"><button type="button" class="btn" onClick={() => settings.openExternal("https://github.com/FlyingViet/cantrip/tree/main/Clients/CantripGatewayMac/windows")}>Cantrip Gateway on GitHub</button></FormRow>
      </FormSection>
    </>
  );
}

function FallbackEditor(props: {
  server: SavedMac;
  busy: boolean;
  setBusy: (busy: boolean) => void;
  onSaved: (state: State) => void;
  onCancel: () => void;
}): JSX.Element {
  const { server } = props;
  const [fallbackURL, setFallbackURL] = useState(server.fallbackURL ?? "");
  const [clientId, setClientId] = useState("");
  const [clientSecret, setClientSecret] = useState("");
  const [clearToken, setClearToken] = useState(false);
  const [err, setErr] = useState<string | null>(null);

  const save = async () => {
    setErr(null);
    props.setBusy(true);
    try {
      const res = await settings.updateFallback({
        id: server.id,
        fallbackURL,
        cfAccessClientId: clientId,
        cfAccessClientSecret: clientSecret,
        clearAccessToken: clearToken,
      });
      if (res.error) setErr(res.error);
      else if (res.state) props.onSaved(res.state);
    } finally {
      props.setBusy(false);
    }
  };

  return (
    <div
      class="fallback-editor"
      role="group"
      aria-label={`Fallback remote settings for ${server.name}`}
      onKeyDown={(e) => {
        if (e.key === "Escape") { e.preventDefault(); props.onCancel(); }
      }}
    >
      <div class="caption muted">
        Edit Fallback Remote HTTPS URL &amp; Cloudflare Access Service Token without unpairing. Changing or clearing the URL clears any saved Access token.
      </div>
      <label class="col" style={{ gap: "4px" }}>
        <span class="caption muted">Fallback Remote URL (HTTPS)</span>
        <input class="text-field" type="url" autocomplete="off" spellcheck={false}
          placeholder="https://cantrip.example.com"
          value={fallbackURL} disabled={props.busy}
          onInput={(e) => setFallbackURL((e.target as HTMLInputElement).value)} />
      </label>
      {fallbackURL.trim() ? (
        <>
          <label class="col" style={{ gap: "4px" }}>
            <span class="caption muted">Cloudflare Access Client ID</span>
            <input class="text-field" type="text" autocomplete="off" spellcheck={false}
              placeholder={server.hasAccessToken && !clearToken ? "Saved — enter to replace" : "Optional"}
              value={clientId} disabled={props.busy || clearToken}
              onInput={(e) => setClientId((e.target as HTMLInputElement).value)} />
          </label>
          <label class="col" style={{ gap: "4px" }}>
            <span class="caption muted">Cloudflare Access Client Secret</span>
            <input class="text-field" type="password" autocomplete="new-password" spellcheck={false}
              placeholder={server.hasAccessToken && !clearToken ? "Saved — enter to replace" : "Optional"}
              value={clientSecret} disabled={props.busy || clearToken}
              onInput={(e) => setClientSecret((e.target as HTMLInputElement).value)} />
          </label>
          {server.hasAccessToken ? (
            <label class="row caption" style={{ gap: "8px" }}>
              <input type="checkbox" checked={clearToken} disabled={props.busy}
                onChange={(e) => setClearToken((e.target as HTMLInputElement).checked)} />
              Clear saved Cloudflare Access Service Token
            </label>
          ) : null}
        </>
      ) : null}
      {err ? <span class="alert-text" role="alert"><Icon name="exclamationmark.triangle" size={14} />{err}</span> : null}
      <div class="row" style={{ gap: "8px" }}>
        <button type="button" class="btn primary small" disabled={props.busy} onClick={() => void save()}>Save Fallback</button>
        <button type="button" class="btn small" disabled={props.busy} onClick={props.onCancel}>Cancel</button>
      </div>
    </div>
  );
}

function AddServer(props: { busy: boolean; setBusy: (busy: boolean) => void; link: string | null; clearLink: () => void }): JSX.Element {
  const [form, setForm] = useState<Form>(emptyForm);
  const [checks, setChecks] = useState<Check[]>([]);
  const [error, setError] = useState<string | null>(null);
  const [saved, setSaved] = useState<string | null>(null);
  const [linkText, setLinkText] = useState("");
  const [showToken, setShowToken] = useState(false);
  const tokenRef = useRef<HTMLInputElement>(null);
  const addRef = useRef<HTMLButtonElement>(null);
  const set = (change: Partial<Form>) => { setForm({ ...form, ...change }); setSaved(null); };

  const useLink = async (value: string) => {
    setError(null);
    if (!value.trim()) { setError("Paste the pairing link first."); return; }
    const result = await settings.parseLink(value.trim());
    if ("error" in result) { setError(result.error); return; }
    setForm({
      ...emptyForm,
      ...result.server,
      fallbackURL: result.server.fallbackURL ?? "",
      token: result.token,
    });
    setLinkText("");
    setSaved(`Filled in ${result.server.name || "the Mac"} from the pairing link. Review it, then choose Add Server.`);
    requestAnimationFrame(() => addRef.current?.focus());
  };
  useEffect(() => {
    if (props.link) { void useLink(props.link); props.clearLink(); }
  }, [props.link]);

  const run = async (action: "test" | "add") => {
    setError(null);
    setSaved(null);
    props.setBusy(true);
    try {
      const result = action === "test" ? await settings.test(form) : await settings.add(form);
      if ("checks" in result && result.checks) setChecks(result.checks);
      if ("error" in result && result.error) {
        setError(result.error);
        if (/token/i.test(result.error)) tokenRef.current?.focus();
      } else if (action === "add") {
        setForm(emptyForm);
        setSaved((result as { selected?: boolean }).selected ? "Server saved and connected." : "Server saved. Select it above to connect.");
      } else {
        const ok = (result as { checks: Check[] }).checks.filter((check) => check.ok).length;
        setSaved(ok ? `${ok} of ${(result as { checks: Check[] }).checks.length} routes connected.` : null);
      }
    } finally {
      props.setBusy(false);
    }
  };

  const disabled = props.busy;
  return (
    <>
      <FormSection header="Pair with a Link" footer={<>On the Mac, run <code>cantrip pair --direct</code> and paste the cantripagent:// link it prints. Opening such a link on this PC fills it in too.</>}>
        <FormRow>
          <input class="text-field grow" type="text" autocomplete="off" spellcheck={false} aria-label="Pairing link" placeholder="cantripagent://pair?…"
            value={linkText} disabled={disabled} onInput={(event) => setLinkText((event.target as HTMLInputElement).value)}
            onKeyDown={(event) => { if (event.key === "Enter") { event.preventDefault(); void useLink(linkText); } }} />
          <button type="button" class="btn" disabled={disabled} onClick={() => void useLink(linkText)}>Use Link</button>
        </FormRow>
      </FormSection>

      <section class="form-section">
        <div class="form-header plain">Add Cantrip Remote</div>
        <div class="form-group">
          <FormRow>
            <input class="text-field grow plain-field" type="text" autocomplete="off" placeholder="Server name (optional)" aria-label="Server name (optional)"
              value={form.name} disabled={disabled} onInput={(event) => set({ name: (event.target as HTMLInputElement).value })} />
          </FormRow>
          <FormRow>
            <input class="text-field grow plain-field" type="url" autocomplete="off" spellcheck={false} placeholder="Tailscale URL (optional)" aria-label="Tailscale URL (optional)"
              value={form.url} disabled={disabled} onInput={(event) => set({ url: (event.target as HTMLInputElement).value })} />
          </FormRow>
          <FormRow>
            <input ref={tokenRef} class="text-field grow plain-field" type={(showToken ? "text" : "password") as "text"} autoComplete="off" spellcheck={false} placeholder="Pairing token" aria-label="Pairing token"
              value={form.token} disabled={disabled} onInput={(event) => set({ token: (event.target as HTMLInputElement).value })} />
            <button type="button" class="btn small" aria-pressed={showToken} onClick={() => setShowToken(!showToken)}>{showToken ? "Hide" : "Show"}</button>
          </FormRow>
          <FormRow>
            <input class="text-field grow plain-field" type="text" autocomplete="off" spellcheck={false} placeholder="Direct address, e.g. 192.168.0.20:8766" aria-label="Direct address"
              title="The host's IP address and the encrypted port from its Remote control settings"
              value={form.directAddress} disabled={disabled} onInput={(event) => set({ directAddress: (event.target as HTMLInputElement).value })} />
          </FormRow>
          <FormRow>
            <input class="text-field grow plain-field" type="url" autocomplete="off" spellcheck={false}
              placeholder="Fallback Remote URL (optional, HTTPS only)" aria-label="Fallback Remote URL (optional)"
              title="Optional backup HTTPS origin (such as Cloudflare Tunnel) used when LAN and Tailscale are unreachable"
              value={form.fallbackURL} disabled={disabled} onInput={(event) => set({ fallbackURL: (event.target as HTMLInputElement).value })} />
          </FormRow>
          {form.fallbackURL.trim() ? (
            <>
              <FormRow>
                <input class="text-field grow plain-field" type="text" autocomplete="off" spellcheck={false}
                  placeholder="Cloudflare Access Client ID (optional, fallback only)" aria-label="Cloudflare Access Client ID"
                  value={form.cfAccessClientId} disabled={disabled} onInput={(event) => set({ cfAccessClientId: (event.target as HTMLInputElement).value })} />
              </FormRow>
              <FormRow>
                <input class="text-field grow plain-field" type="password" autocomplete="new-password" spellcheck={false}
                  placeholder="Cloudflare Access Client Secret (optional, fallback only)" aria-label="Cloudflare Access Client Secret"
                  value={form.cfAccessClientSecret} disabled={disabled} onInput={(event) => set({ cfAccessClientSecret: (event.target as HTMLInputElement).value })} />
              </FormRow>
            </>
          ) : null}
          <FormRow label="Tailscale / HTTPS only (skip local network)">
            <input type="checkbox" class="switch" checked={form.tailscaleOnly} disabled={disabled} aria-label="Tailscale only (skip local network)"
              onChange={(event) => set({ tailscaleOnly: (event.target as HTMLInputElement).checked })} />
          </FormRow>
          <FormRow>
            <button type="button" class="btn" disabled={disabled || !form.token.trim()} onClick={() => void run("test")}><Icon name="bolt" size={14} />Test Connection</button>
            <button ref={addRef} type="button" class="btn primary" disabled={disabled || !form.token.trim()} onClick={() => void run("add")}><Icon name="plus.circle" size={14} />Add Server</button>
            {disabled ? <Spinner size="small" label="Checking the Mac" /> : null}
          </FormRow>
          {checks.length ? (
            <div class="form-row stack" aria-label="Routes">
              {checks.map((check) => (
                <div key={check.route} class="route-check">
                  <span class={check.ok ? "green" : "red"}>{check.ok ? "✓ Connected" : "✕ Not connected"}</span>
                  <span>{check.route}</span>
                  <span class="caption muted">{check.ok ? `Answered in ${check.milliseconds} ms` : check.message}</span>
                </div>
              ))}
            </div>
          ) : null}
          {saved ? <FormRow><span class="caption green row" role="status"><Icon name="checkmark.circle" size={14} />{saved}</span></FormRow> : null}
          {error ? <FormRow><span class="alert-text" role="alert"><Icon name="exclamationmark.triangle" size={14} />{error}</span></FormRow> : null}
        </div>
        <div class="form-footer">
          Use each Mac's own pairing token. The direct address (the Mac's IP and the encrypted port in its Remote control settings; Auto
          changes at each launch unless you pin it) reaches the Mac end-to-end encrypted on your network, or over Tailscale with the Mac's
          Tailscale address. The HTTPS URL is used when the direct address can't be reached. Tokens are encrypted for this Windows account.
          Adding a server does not change your current connection.
        </div>
      </section>
    </>
  );
}

render(<SettingsApp />, document.getElementById("app")!);
