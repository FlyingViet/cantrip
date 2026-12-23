// Pure 8-wire-page -> 7-destination Settings projection, 10-to-7 migration, scope metadata,
// backend Ready/Unavailable partitioning, and prerequisite-aware unified Search for Windows Gateway.
// Mirrors Clients/CantripIOS/Sources/Settings/SettingsProjection.swift with zero DOM imports.
import type {
  BackendHealth, SettingsField, SettingsManifest, SettingsSection, SettingsValue,
} from "../../api/types";
import type { IconName } from "../icons";
import { isFieldVisible } from "./macSettingsLogic";

export type SettingsDestinationID = "general" | "models" | "workspace" | "tools" | "voice" | "devices" | "privacy";

export type SettingsScopeKind = "thisDevice" | "thisMac" | "allTabs" | "allPairedDevices";

export interface SettingsDestinationMeta {
  id: SettingsDestinationID;
  title: string;
  summary: string;
  icon: IconName;
  legacyValue: string;
}

export const SETTINGS_DESTINATIONS: readonly SettingsDestinationMeta[] = [
  { id: "devices", title: "Devices", summary: "Paired Macs, Remote Control, QR pairing, Watch and View Mac", icon: "antenna.radiowaves.left.and.right", legacyValue: "macs" },
  { id: "general", title: "General", summary: "Interface, startup, CLI and updates", icon: "gearshape", legacyValue: "appearance" },
  { id: "models", title: "Models", summary: "Active backend, models, tiers, quotas and backups", icon: "cpu", legacyValue: "models" },
  { id: "workspace", title: "Workspace & Memory", summary: "Cantrip Home, tabs, memory vault, Muse and build resources", icon: "house", legacyValue: "home" },
  { id: "tools", title: "Tools & Integrations", summary: "MCP servers, Skills, Hooks, GitHub and OpenAI API", icon: "point.3.connected", legacyValue: "tools" },
  { id: "voice", title: "Voice & Alerts", summary: "Full-Duplex Voice, speech, dictation and reply voice", icon: "waveform", legacyValue: "voice" },
  { id: "privacy", title: "Privacy & Safety", summary: "Location, personal context, Privacy Gate, Policy, Sandbox and Secrets", icon: "lock.shield.fill", legacyValue: "location" },
];

export const LAST_PAGE_V2_KEY = "cantrip.settings.lastPage.v2";
export const LAST_PAGE_LEGACY_KEY = "cantrip.settings.lastPage";

export const BACKEND_SECTION_IDS = new Set(["claude", "copilot", "codex", "antigravity", "local", "copilotRemote"]);

export function backendSectionID(backendID: string): string {
  switch (backendID.toLowerCase()) {
    case "claude":
    case "claudecode":
    case "claude code":
      return "claude";
    case "copilot":
      return "copilot";
    case "codex":
      return "codex";
    case "antigravity":
    case "agy":
      return "antigravity";
    case "local":
    case "localmodel":
    case "local model":
      return "local";
    case "copilotremote":
    case "copilot remote":
      return "copilotRemote";
    default:
      return backendID;
  }
}

export function scopeLabel(scope: SettingsScopeKind, macName: string): string {
  const mac = macName || "your Mac";
  switch (scope) {
    case "thisDevice": return "This PC";
    case "thisMac": return "This Mac";
    case "allTabs": return `All tabs on ${mac}`;
    case "allPairedDevices": return "Affects all paired devices";
  }
}

/** What a cluster's pages are listed under on Devices; undefined for every other page. */
export function linkGroupTitle(sectionID: string): string | undefined {
  if (sectionID.startsWith("member.")) return "Members";
  return sectionID.startsWith("service.") ? "Services" : undefined;
}

/** Sections drawn inline, each on its own; neighbouring pages (`link`) of one kind share a list of rows. */
export function groupLinkSections<T extends { section: SettingsSection }>(sections: readonly T[]): Array<{ links: boolean; items: T[] }> {
  const groups: Array<{ links: boolean; items: T[] }> = [];
  for (const item of sections) {
    const last = groups[groups.length - 1], links = item.section.link === true;
    if (links && last?.links && linkGroupTitle(last.items[0].section.id) === linkGroupTitle(item.section.id)) last.items.push(item);
    else groups.push({ links, items: [item] });
  }
  return groups;
}

/** Migrates any of the 7 new destination IDs OR any of the 10 legacy 10-page IDs. */
export function migrateSettingsDestination(raw: string | null | undefined): SettingsDestinationID | null {
  const normalized = (raw ?? "").trim().toLowerCase();
  if (!normalized) return null;
  if (SETTINGS_DESTINATIONS.some((d) => d.id === normalized)) return normalized as SettingsDestinationID;
  switch (normalized) {
    case "macs":
    case "connection":
      return "devices";
    case "home":
    case "memory":
    case "home-tabs":
    case "workspace-memory":
      return "workspace";
    case "notifications":
    case "alerts":
    case "voice-alerts":
      return "voice";
    case "location":
    case "safety":
    case "privacy-safety":
      return "privacy";
    case "appearance":
    case "about":
    case "updates":
      return "general";
    case "tools-integrations":
      return "tools";
    default:
      return null;
  }
}

export interface KeyValueStorage {
  getItem(key: string): string | null;
  setItem(key: string, value: string): void;
}

export function restoreSettingsDestination(storage: KeyValueStorage): SettingsDestinationID {
  const v2 = migrateSettingsDestination(storage.getItem(LAST_PAGE_V2_KEY));
  if (v2) return v2;
  const legacy = migrateSettingsDestination(storage.getItem(LAST_PAGE_LEGACY_KEY));
  return legacy ?? "devices";
}

export function saveSettingsDestination(id: SettingsDestinationID, storage: KeyValueStorage): void {
  const meta = SETTINGS_DESTINATIONS.find((d) => d.id === id);
  storage.setItem(LAST_PAGE_V2_KEY, id);
  if (meta) storage.setItem(LAST_PAGE_LEGACY_KEY, meta.legacyValue);
}

export interface ProjectedSection {
  id: string;
  wirePageID: string;
  wireSectionID: string;
  destination: SettingsDestinationID;
  isAdvanced: boolean;
  scope: SettingsScopeKind;
  section: SettingsSection;
}

export interface ProjectedDestination {
  destination: SettingsDestinationID;
  primary: ProjectedSection[];
  advanced: ProjectedSection[];
}

export function projectSettingsManifest(
  manifest: SettingsManifest | null,
  values: ReadonlyMap<string, SettingsValue>,
  options: { filterVisible?: boolean } = {},
): Record<SettingsDestinationID, ProjectedDestination> {
  const filterVisible = options.filterVisible !== false;
  const result: Record<SettingsDestinationID, ProjectedDestination> = {
    general: { destination: "general", primary: [], advanced: [] },
    models: { destination: "models", primary: [], advanced: [] },
    workspace: { destination: "workspace", primary: [], advanced: [] },
    tools: { destination: "tools", primary: [], advanced: [] },
    voice: { destination: "voice", primary: [], advanced: [] },
    devices: { destination: "devices", primary: [], advanced: [] },
    privacy: { destination: "privacy", primary: [], advanced: [] },
  };
  if (!manifest) return result;

  const push = (
    id: string,
    wirePageID: string,
    wireSectionID: string,
    destination: SettingsDestinationID,
    isAdvanced: boolean,
    scope: SettingsScopeKind,
    section: Omit<SettingsSection, "fields">,
    fields: SettingsField[],
  ) => {
    const visible = filterVisible ? fields.filter((f) => isFieldVisible(f, values)) : fields;
    if (!visible.length) return;
    const item: ProjectedSection = {
      id,
      wirePageID,
      wireSectionID,
      destination,
      isAdvanced,
      scope,
      section: { ...section, fields: visible },
    };
    if (isAdvanced) result[destination].advanced.push(item);
    else result[destination].primary.push(item);
  };

  for (const page of manifest.pages) {
    for (const section of page.sections) {
      const key = `${page.id}/${section.id}`;
      switch (key) {
        case "appearance/panel":
        case "about/startup":
        case "about/cli":
          push(key, page.id, section.id, "general", false, "thisMac", section, section.fields);
          break;
        case "models/defaults": {
          const modelFields = section.fields.filter((f) => f.key !== "allowActions");
          const autonomyFields = section.fields.filter((f) => f.key === "allowActions");
          push("models/defaults", page.id, section.id, "models", false, "allTabs", section, modelFields);
          push(
            "models/defaults/autonomy",
            page.id,
            "autonomy",
            "privacy",
            false,
            "allTabs",
            { id: "autonomy", ...(section.scopeLabel ? { scopeLabel: section.scopeLabel } : {}), title: "Autonomy & action consent", footer: "Every tool call is still checked against Agent Policy and Privacy Gate." },
            autonomyFields,
          );
          break;
        }
        case "models/duplexVoice":
          push(key, page.id, section.id, "voice", false, "thisMac", section, section.fields);
          break;
        case "models/acp":
          push(key, page.id, section.id, "models", true, "allTabs", section, section.fields);
          break;
        case "home/home":
        case "home/tabs":
        case "memory/memory":
        case "tools/muse":
          push(key, page.id, section.id, "workspace", false, "allTabs", section, section.fields);
          break;
        case "home/childTabs":
        case "home/builds":
        case "about/simulators":
        case "about/storage":
          push(key, page.id, section.id, "workspace", true, "allTabs", section, section.fields);
          break;
        case "tools/endpoint":
        case "tools/skills":
          push(key, page.id, section.id, "tools", false, "allTabs", section, section.fields);
          break;
        case "tools/codeMode":
        case "tools/cli":
          push(key, page.id, section.id, "tools", true, "allTabs", section, section.fields);
          break;
        case "macs/remote": {
          const portKeys = new Set(["remoteControlPort", "remoteLANPort"]);
          const primaryRemote = section.fields.filter((f) => !portKeys.has(f.key));
          const portFields = section.fields.filter((f) => portKeys.has(f.key));
          push("macs/remote", page.id, section.id, "devices", false, "allPairedDevices", section, primaryRemote);
          push(
            "macs/remote/ports",
            page.id,
            "remotePorts",
            "devices",
            true,
            "thisMac",
            { id: "remotePorts", ...(section.scopeLabel ? { scopeLabel: section.scopeLabel } : {}), title: "Network ports", footer: "Loopback HTTP port for Tailscale Serve and optional pinned LAN direct port." },
            portFields,
          );
          break;
        }
        case "macs/pairing":
        case "macs/watch":
        case "about/access":
          push(key, page.id, section.id, "devices", false, "thisMac", section, section.fields);
          break;
        case "location/mac":
        case "memory/context":
          push(key, page.id, section.id, "privacy", false, "allTabs", section, section.fields);
          break;
        default: {
          if (page.id === "macs") {
            // The cluster's sections, only there with more than one device.
            push(key, page.id, section.id, "devices", false, "thisMac", section, section.fields);
          } else if (page.id === "models") {
            push(key, page.id, section.id, "models", false, "allTabs", section, section.fields);
          } else {
            const fallback = migrateSettingsDestination(page.id) ?? "general";
            push(key, page.id, section.id, fallback, false, "allTabs", section, section.fields);
          }
          break;
        }
      }
    }
  }
  return result;
}

export function partitionWindowsBackends(
  backends: readonly BackendHealth[],
): { primary: BackendHealth[]; unavailable: BackendHealth[] } {
  const primary: BackendHealth[] = [];
  const unavailable: BackendHealth[] = [];
  for (const item of backends) {
    const state = (item.state ?? "").toLowerCase();
    if (state === "notinstalled" || state === "unavailable" || state === "missing") {
      unavailable.push(item);
    } else {
      primary.push(item);
    }
  }
  return { primary, unavailable };
}

export interface SettingsSearchHit {
  id: string;
  title: string;
  subtitle: string;
  destination: SettingsDestinationID;
  sectionID?: string;
  fieldKey?: string;
  isAdvanced: boolean;
  openUnavailableBackends?: boolean;
  scopeLabel: string;
  prerequisiteHint?: string;
  prerequisiteFieldKey?: string;
}

interface NativeSearchItem {
  id: string;
  title: string;
  subtitle: string;
  keywords: string[];
  destination: SettingsDestinationID;
  scope: SettingsScopeKind;
  isAdvanced?: boolean;
}

const NATIVE_ITEMS: readonly NativeSearchItem[] = [
  { id: "native.pairedMacs", title: "Paired Macs & Connection", subtitle: "Pair, switch, test routes, or remove Macs", keywords: ["macs", "pair", "qr", "connection", "tailscale", "lan", "direct", "fallback"], destination: "devices", scope: "thisDevice" },
  { id: "native.pause", title: "Pause Agent", subtitle: "Stop every request from this PC until resumed", keywords: ["pause", "stop", "general"], destination: "general", scope: "thisDevice" },
  { id: "native.version", title: "App version & logs", subtitle: "Gateway version and diagnostic log folder", keywords: ["about", "version", "log", "updates"], destination: "general", scope: "thisDevice" },
  { id: "native.backends", title: "Agent backends & sign-ins", subtitle: "Ready backends and Add another backend setup", keywords: ["claude", "copilot", "codex", "antigravity", "backend", "sign in"], destination: "models", scope: "allTabs" },
  { id: "native.acpProfiles", title: "ACP Profiles", subtitle: "Agent Client Protocol stdio CLI profiles", keywords: ["acp", "profiles", "agents", "opencode", "gemini", "cursor", "kiro", "advanced"], destination: "models", scope: "allTabs", isAdvanced: true },
  { id: "native.buildResources", title: "Build Resources", subtitle: "Heavy build queue, build root, and resource limits", keywords: ["build", "builds", "resources", "queue", "slots", "advanced"], destination: "workspace", scope: "allTabs", isAdvanced: true },
  { id: "native.mcp", title: "MCP Servers", subtitle: "Shared Model Context Protocol servers on your Mac", keywords: ["mcp", "servers", "integrations", "tools"], destination: "tools", scope: "allTabs" },
  { id: "native.hooks", title: "Cantrip Hooks", subtitle: "Deterministic lifecycle hooks and repo trust", keywords: ["hooks", "trust", "automation", "advanced"], destination: "tools", scope: "allTabs", isAdvanced: true },
  { id: "native.github", title: "GitHub sign-in", subtitle: "Sign the Mac's gh CLI into github.com", keywords: ["github", "gh", "login", "sign in"], destination: "tools", scope: "allTabs" },
  { id: "native.voice", title: "Speech recognition & reply voice", subtitle: "Voice input and spoken replies on this PC", keywords: ["voice", "speech", "stt", "tts", "dictation", "duplex"], destination: "voice", scope: "thisDevice" },
  { id: "native.location", title: "Share PC location", subtitle: "Approximate or precise location from Windows Location service", keywords: ["location", "weather", "precise", "privacy"], destination: "privacy", scope: "thisDevice" },
  { id: "native.sandbox", title: "Seatbelt Sandbox status", subtitle: "Verified OS-level workspace-write and offline confinement", keywords: ["sandbox", "seatbelt", "workspace-write", "offline", "isolation", "advanced"], destination: "privacy", scope: "allTabs", isAdvanced: true },
  { id: "native.securitySummary", title: "Privacy Gate, Agent Policy & Pairing Security", subtitle: "Safety overview and direct jump to LAN listener revocation", keywords: ["privacy", "gate", "policy", "secrets", "revoke", "lan"], destination: "privacy", scope: "allPairedDevices" },
];

/** Filters top-level Settings destinations whose title or summary matches every search term. */
export function filterSettingsDestinations(rawQuery: string): SettingsDestinationMeta[] {
  const terms = rawQuery.trim().toLowerCase().split(/\s+/).filter(Boolean);
  if (!terms.length) return [...SETTINGS_DESTINATIONS];
  return SETTINGS_DESTINATIONS.filter((dest) => {
    const haystack = `${dest.title} ${dest.summary}`.toLowerCase();
    return terms.every((t) => haystack.includes(t));
  });
}

/**
 * Prerequisite-aware unified Settings Search across manifest fields (labels & help ONLY — never
 * live values, tokens, account names, or private paths) AND native Windows settings.
 */
export function searchSettings(
  rawQuery: string,
  manifest: SettingsManifest | null,
  values: ReadonlyMap<string, SettingsValue>,
  macName: string,
  unavailableBackendSectionIDs: ReadonlySet<string> = new Set(),
): SettingsSearchHit[] {
  const terms = rawQuery.trim().toLowerCase().split(/\s+/).filter(Boolean);
  if (!terms.length) return [];

  const hits: SettingsSearchHit[] = [];
  const seen = new Set<string>();
  const matches = (parts: string[]) => {
    const haystack = parts.join(" ").toLowerCase();
    return terms.every((t) => haystack.includes(t));
  };

  if (manifest) {
    const allFields = new Map<string, SettingsField>();
    for (const p of manifest.pages) {
      for (const s of p.sections) {
        for (const f of s.fields) if (!allFields.has(f.key)) allFields.set(f.key, f);
      }
    }
    const projected = projectSettingsManifest(manifest, values, { filterVisible: false });
    for (const dest of SETTINGS_DESTINATIONS) {
      const bucket = projected[dest.id];
      for (const sec of [...bucket.primary, ...bucket.advanced]) {
        const sLabel = sec.section.scopeLabel ?? scopeLabel(sec.scope, macName);
        for (const field of sec.section.fields) {
          if (!matches([field.label, field.help ?? "", sec.section.title, dest.title, sec.isAdvanced ? "advanced" : "", sLabel])) {
            continue;
          }
          const visible = isFieldVisible(field, values);
          let prerequisiteHint: string | undefined;
          let prerequisiteFieldKey: string | undefined;
          if (!visible && field.visibleWhen) {
            prerequisiteFieldKey = field.visibleWhen.key;
            const controller = allFields.get(field.visibleWhen.key)?.label ?? field.visibleWhen.key;
            prerequisiteHint = `Requires ${controller} to be turned on`;
          }
          const id = `field.${field.key}`;
          if (seen.has(id)) continue;
          seen.add(id);
          const isUnavailableBackend = dest.id === "models"
            && BACKEND_SECTION_IDS.has(sec.wireSectionID)
            && unavailableBackendSectionIDs.has(sec.wireSectionID);
          const pathText = isUnavailableBackend
            ? `${dest.title} › Add another backend › ${sec.section.title}`
            : (sec.isAdvanced ? `${dest.title} › Advanced › ${sec.section.title}` : `${dest.title} › ${sec.section.title}`);
          hits.push({
            id,
            title: field.label,
            subtitle: prerequisiteHint ?? pathText,
            destination: dest.id,
            sectionID: sec.section.link ? sec.wireSectionID : undefined,
            fieldKey: visible ? field.key : prerequisiteFieldKey,
            isAdvanced: sec.isAdvanced,
            openUnavailableBackends: isUnavailableBackend,
            scopeLabel: sLabel,
            prerequisiteHint,
            prerequisiteFieldKey,
          });
        }
      }
    }
  }

  for (const item of NATIVE_ITEMS) {
    const meta = SETTINGS_DESTINATIONS.find((d) => d.id === item.destination)!;
    const sLabel = scopeLabel(item.scope, macName);
    if (!matches([item.title, item.subtitle, meta.title, sLabel, ...item.keywords])) continue;
    if (seen.has(item.id)) continue;
    seen.add(item.id);
    hits.push({
      id: item.id,
      title: item.title,
      subtitle: item.subtitle,
      destination: item.destination,
      isAdvanced: Boolean(item.isAdvanced),
      scopeLabel: sLabel,
    });
  }
  return hits;
}
