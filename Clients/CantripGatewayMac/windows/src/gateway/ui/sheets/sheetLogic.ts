// Pure rules behind the tool sheets, ported from the shared Hermes Swift views so they can be unit
// tested: model settings (CantripModelSettings.swift), tab names (ChatTabMetadata.swift), Copilot
// usage (CopilotUsageView.swift), memory paging (CantripMemoryView.swift), GitHub builds
// (GitHubBuildsView.swift), maintenance (CantripMaintenanceView.swift), Skills & Rules (CantripSkills.swift),
// backend status (BackendStatus.swift) and View Mac's AES-GCM framing (CantripMacAccess.swift). No DOM or API client imports, so it runs under Node.
import type {
  BackendHealth, BackendState, BackendsSnapshot, GitHubAuth, CopilotQuotaBucket, CopilotUsageSnapshot, MCPServer, SkillEntry, SkillsDrift, SkillsRule, SkillsSnapshot, DesktopCommand, DesktopFrame, GitHubBuildJob, GitHubBuildRepository,
  GitHubBuildSnapshot, MacPermissionState, MaintenanceAction, MaintenanceJob, MaintenanceRequest, MaintenanceSnapshot,
  MemoryCatalog, MemoryCategory, MemoryEntry, MemoryPage, ModelOption, ModelSelection, ModelSettingsSnapshot,
  ModelSettingsUpdateRequest, PrivateLocalAPI, PrivateLocalConfiguration, PrivateLocalToolServer, PrivateLocalTools, RemoteSessionSummary, UsageFallbackChoice, UsageFallbackEntryChange, UsageFallbackRequest,
  UsageFallbackSnapshot,
  AntigravityLimitBucket, AntigravityUsageState, ClaudeLimitWindow, ClaudeUsageState, CodexLimitWindow, CodexUsageState,
} from "../../api/types";
import { MAINTENANCE_ACTIONS } from "../../api/types";
import type { AgentWindow, AgentWindowPicture, BackendID, BackendsAction, BackendSignIn, TabDevice, TabPlacementResponse } from "../../api/types";

// MARK: Errors

/** `CantripRemoteError.invalidResponse`. */
export const INVALID_RESPONSE = "Cantrip returned an invalid HTTP response.";

export class InvalidResponseError extends Error {
  constructor() {
    super(INVALID_RESPONSE);
  }
}

/** The HTTP status of an `APIError`-like error (0 when the Mac couldn't be reached). */
export function errorStatus(error: unknown): number | undefined {
  const status = (error as { status?: unknown } | null | undefined)?.status;
  return typeof status === "number" ? status : undefined;
}

export function errorText(error: unknown): string {
  if (error instanceof Error) return error.message;
  return String(error);
}

/** 404/405: Cantrip on the Mac predates the route. */
export function isUnsupported(error: unknown): boolean {
  const status = errorStatus(error);
  return status === 404 || status === 405;
}

/** Transport failures and 502/503/504 (`CantripRemoteError.isRouteFailure`). */
export function isRouteFailure(error: unknown): boolean {
  const status = errorStatus(error);
  return status === 0 || status === 502 || status === 503 || status === 504;
}

/** A failed write's message; after a route failure it may still have reached the Mac (CantripRemoteModel.mutate). */
export function writeFailure(error: unknown): string {
  const message = errorText(error);
  if (!isRouteFailure(error) || /may have (gone through|reached)/i.test(message)) return message;
  return `${message} The request may have reached Cantrip. Check the session before sending again.`;
}

// MARK: Text

const graphemes = typeof Intl !== "undefined" && "Segmenter" in Intl
  ? new Intl.Segmenter(undefined, { granularity: "grapheme" })
  : null;

/** Swift's `String.count` (extended grapheme clusters). */
export function graphemeCount(text: string): number {
  if (!graphemes) return Array.from(text).length;
  let count = 0;
  for (const _ of graphemes.segment(text)) count++;
  return count;
}

/** Foundation's `capitalized`: each whitespace-separated word gets an uppercase first letter. */
export function capitalized(text: string): string {
  return text.replace(/\S+/g, (word) => word.charAt(0).toUpperCase() + word.slice(1).toLowerCase());
}

export function utf8Length(text: string): number {
  return new TextEncoder().encode(text).length;
}

/** "Oct 23, 2026, 1:08 AM" (`formatted(date: .abbreviated, time: .shortened)`). */
export function formatDateTime(date: Date, locale?: string): string {
  return date.toLocaleString(locale, { dateStyle: "medium", timeStyle: "short" });
}

/** SwiftUI `Text(date, style: .relative)`: the two largest units, e.g. "3 minutes, 5 seconds". */
export function relativeDuration(date: Date, now = Date.now()): string {
  const seconds = Math.floor(Math.abs(now - date.getTime()) / 1000);
  const units: [string, number][] = [["day", 86400], ["hour", 3600], ["minute", 60], ["second", 1]];
  const counts = units.map(([name, size], index) => {
    const larger = index === 0 ? Infinity : units[index - 1][1];
    return { name, count: Math.floor((seconds % larger) / size) };
  });
  const first = counts.findIndex((unit) => unit.count > 0);
  if (first < 0) return "0 seconds";
  return counts.slice(first, first + 2).filter((unit) => unit.count > 0)
    .map((unit) => `${unit.count} ${unit.name}${unit.count === 1 ? "" : "s"}`).join(", ");
}

// MARK: Rename tab (ChatTabMetadata.rename)

export const TAB_NAME_LIMIT = 80;

/** The rename field's starting text: the custom title, else the automatic one. */
export function initialTabName(session: Pick<RemoteSessionSummary, "title" | "customTitle">): string {
  return session.customTitle ? session.customTitle : session.title;
}

/** Whitespace runs collapse to one space; "" means "use the automatic name". */
export function normalizeTabName(name: string): string {
  return name.split(/[\s\u0085]+/).filter(Boolean).join(" ");
}

export function tabNameError(name: string): string | null {
  return graphemeCount(normalizeTabName(name)) > TAB_NAME_LIMIT ? "Tab names must be 80 characters or fewer." : null;
}

// MARK: Model settings (CantripModelSettings.swift)

/** "272k", "1.05M" (CantripModelOption.tokenLabel). */
export function tokenLabel(tokens: number): string {
  const divisor = tokens >= 1_000_000 ? 1_000_000 : tokens >= 1000 ? 1000 : 1;
  const suffix = divisor === 1_000_000 ? "M" : divisor === 1000 ? "k" : "";
  return (tokens / divisor).toFixed(3).replace(/\.?0+$/, "") + suffix;
}

/** "Standard - 272k input" (CantripModelOption.contextLabel); the raw tier without model info. */
export function contextLabel(info: ModelOption | undefined, tier: string): string {
  if (!info) return tier;
  const name = tier === "default" ? "Standard" : tier === "long_context" ? "Long" : tier;
  const budget = tier === "default" ? info.defaultContextPromptTokens
    : tier === "long_context" ? info.longContextPromptTokens : undefined;
  return budget !== undefined ? `${name} - ${tokenLabel(budget)} input` : name;
}

/** The catalog entry for a selection ("" = the CLI's default model). */
export function modelInfo(settings: ModelSettingsSnapshot | null | undefined, selection: ModelSelection): ModelOption | undefined {
  if (!settings) return undefined;
  const id = selection.model === "" ? settings.fileDefaultModel : selection.model;
  return id === undefined ? undefined : settings.models.find((model) => model.id === id);
}

export function modelValidationError(settings: ModelSettingsSnapshot, selection: ModelSelection): string | null {
  const info = modelInfo(settings, selection);
  if (selection.model !== "" && !info) return "This model is no longer in the Mac's catalog.";
  if (selection.effort !== "" && !info?.reasoningEfforts?.includes(selection.effort)) {
    return "Choose a supported effort or Model default.";
  }
  if (selection.contextTier !== "" && !info?.contextTiers?.includes(selection.contextTier)) {
    return "Choose a supported context window or CLI default.";
  }
  return null;
}

/** A model as the picker lists it: the Mac's name for it ("opus — Opus 5.5"), or its id (CantripModelSettings.label). */
export function modelLabel(settings: ModelSettingsSnapshot | null | undefined, id: string): string {
  return settings?.models.find((model) => model.id === id)?.displayName?.trim() || id;
}

/** A picker's values: the supported ones plus the current choice, without "" or repeats. */
export function pickerChoices(values: readonly string[] | undefined, selected: string): string[] {
  const seen = new Set<string>();
  return [...(values ?? []), selected].filter((value) => value !== "" && !seen.has(value) && Boolean(seen.add(value)));
}

/** Choosing a model resets effort and picks Standard context when the model offers it. */
export function selectModel(settings: ModelSettingsSnapshot, selection: ModelSelection, model: string): ModelSelection {
  const next = { ...selection, model, effort: "" };
  const info = modelInfo(settings, next);
  return { ...next, contextTier: info?.contextTiers?.includes("default") ? "default" : "" };
}

/** POST body (CantripModelSettingsChange): only revision and usesDefaults when inheriting. */
export function modelSettingsChange(revision: string, selection: ModelSelection | null): ModelSettingsUpdateRequest {
  if (!selection) return { revision, usesDefaults: true };
  return { revision, usesDefaults: false, model: selection.model, effort: selection.effort, contextTier: selection.contextTier };
}

// MARK: Tab backend (SessionModelSettingsView's Backend picker)

/** The Backend picker's value for following the Mac's backend, as `?backend=` spells it. */
export const MAC_BACKEND = "mac";

/** The backend a tab's settings say it runs on: its own, else the Mac's (`MAC_BACKEND`). */
export function tabBackendValue(settings: Pick<ModelSettingsSnapshot, "ownBackend"> | null | undefined): string {
  return settings?.ownBackend ?? MAC_BACKEND;
}

/** The Backend picker's choices, or null to hide it (Cantrip Home, Macs before tab backends): the Mac's backend,
 * then each backend with why it may not run; one whose CLI isn't installed can't be picked. */
export function tabBackendChoices(settings: ModelSettingsSnapshot | null | undefined, selected = MAC_BACKEND):
  { value: string; label: string; disabled?: boolean }[] | null {
  if (!settings?.backends?.length) return null;
  const choices = [
    { value: MAC_BACKEND, label: settings.macBackend ? `Mac's backend (${settings.macBackend})` : "Mac's backend" },
    ...settings.backends.map((choice) => ({
      value: choice.id, label: choice.note ? `${choice.label} — ${choice.note}` : choice.label, disabled: !choice.available,
    })),
  ];
  return choices.some((choice) => choice.value === selected) ? choices : [...choices, { value: selected, label: selected }];
}

/** The name of the backend a picker value runs on. */
export function tabBackendName(settings: ModelSettingsSnapshot | null | undefined, value: string): string {
  if (value === MAC_BACKEND) return settings?.macBackend ?? "the Mac's backend";
  return settings?.backends?.find((choice) => choice.id === value)?.label ?? value;
}

/** Shown while the draft runs the tab on another backend than it does now. */
export function tabBackendNote(name: string): string {
  return `The next message runs on ${name} and continues this conversation with the recent history.`;
}

/** GET model-settings query: another backend's settings (`?backend=`, saving nothing) and/or a catalog refresh. */
export function modelSettingsQuery(backend: string | null, refreshModels: boolean): string {
  const parts = [
    ...(backend === null ? [] : [`backend=${encodeURIComponent(backend)}`]),
    ...(refreshModels ? ["refresh=true"] : []),
  ];
  return parts.length ? `?${parts.join("&")}` : "";
}

/** The sheet's edits: the backend picked, its settings as the Mac sent them, and the model (null = Mac defaults). */
export interface ModelSettingsDraft {
  backend: string;
  settings: ModelSettingsSnapshot;
  selection: ModelSelection | null;
}

/** POST body for Save, against the tab's settings as loaded (their revision, even when the draft shows another
 * backend's). `backend` is sent only when the draft changes it (null = the Mac's); when the draft backend's models
 * can't be chosen here (`unavailableReason`), only the backend is saved and the tab keeps its model there. */
export function modelSettingsSave(saved: ModelSettingsSnapshot, draft: ModelSettingsDraft): ModelSettingsUpdateRequest {
  if (draft.backend === tabBackendValue(saved)) return modelSettingsChange(saved.revision, draft.selection);
  const backend = draft.backend === MAC_BACKEND ? null : draft.backend;
  if (draft.settings.unavailableReason) return { revision: saved.revision, backend };
  return { ...modelSettingsChange(saved.revision, draft.selection), backend };
}

/** The model settings sheet re-reads every second while the catalog refreshes, at most this many times. */
export const MODEL_REFRESH_POLLS = 30;

// MARK: Private Local (CantripPrivateLocalSettings.swift)

export const DEFAULT_PRIVATE_CONFIGURATION: PrivateLocalConfiguration = {
  baseURL: "http://127.0.0.1:11434", model: "", contextWindow: 8192, systemPrompt: "",
};

/** The "Server API" picker (`PrivateLocalAPI`). */
export const PRIVATE_LOCAL_APIS: readonly { value: PrivateLocalAPI; label: string }[] = [
  { value: "ollama", label: "Ollama" },
  { value: "openai", label: "OpenAI-compatible (oMLX, LM Studio, mlx-serve)" },
];

/** The URL field's label and placeholder for a server API; a Mac without the choice speaks Ollama. */
export function privateURLField(api: PrivateLocalAPI | undefined): { label: string; placeholder: string } {
  return api === "openai"
    ? { label: "Self-hosted server base URL (ending in /v1)", placeholder: "https://your-llm-server/v1" }
    : { label: "Self-hosted Ollama URL", placeholder: "https://your-llm-server/" };
}

/** The server section's footer: OpenAI-compatible servers size their own context. */
export function privateServerFooter(api: PrivateLocalAPI | undefined): string {
  return "Cantrip connects to this server on your behalf. Use your own server's HTTPS URL, including a LAN or Tailscale hostname; reverse-proxy base paths are supported. HTTP is allowed only on loopback. Install models on that server. "
    + (api === "openai"
      ? "Context size is set on the server for OpenAI-compatible servers; saved history is not unlimited model context."
      : "Context size depends on its model and RAM; saved history is not unlimited model context.");
}

export const PRIVATE_TOOLS_FOOTER = "Private Local can look things up with the read-only tools of Cantrip's MCP servers: search, read, list and status, never send, create, change, delete or run. Tools run on the Mac; results go only to your self-hosted model, never to a cloud model. A service server (shown with its address) sends your query to that service, as it does from other tabs. Passwords, browser, file, form and build servers are never offered. Turning tools on starts this tab fresh: earlier messages stay visible but aren't sent to the model.";

/** The line under a tool server's switch (`PrivateLocalToolServer.detail`). */
export function privateToolDetail(server: PrivateLocalToolServer): string {
  if (server.problem) return server.problem;
  if (!server.tools.length) return "No read-only tools.";
  return `${server.tools.length} read-only tool${server.tools.length === 1 ? "" : "s"}, ${server.onDemand ? "loaded when needed" : "always offered"} (about ${server.tokens} tokens)`
    + (server.excluded.length ? `, ${server.excluded.length} left out` : "")
    + (server.service ? `. Sends queries to ${server.service}.` : ". Runs on the Mac and may reach its own service.");
}

export function privateToolServerUsable(server: PrivateLocalToolServer): boolean {
  return !server.blocked && server.tools.length > 0;
}

/** Whether tools use a server: no list means every server. */
export function privateToolsUse(tools: PrivateLocalTools | undefined, name: string): boolean {
  return tools?.servers ? tools.servers.includes(name) : Boolean(tools);
}

/** Switches one server; the first change turns "every server" into the usable servers' names. */
export function privateToolsWithServer(tools: PrivateLocalTools, servers: readonly PrivateLocalToolServer[], name: string, on: boolean): PrivateLocalTools {
  const current = tools.servers ?? servers.filter(privateToolServerUsable).map((server) => server.name);
  const next = current.filter((value) => value !== name);
  if (on) next.push(name);
  return { ...tools, servers: next.sort() };
}

/** The model-list query: `api` only for a Mac that reported one, so older Macs keep their saved choice. */
export function privateModelsQuery(configuration: Pick<PrivateLocalConfiguration, "baseURL" | "api">): string {
  const query = `baseURL=${encodeURIComponent(configuration.baseURL)}`;
  return configuration.api ? `${query}&api=${encodeURIComponent(configuration.api)}` : query;
}

/** The "Server model" picker: the server's models plus the typed one, sorted. */
export function privateModelChoices(models: readonly string[], current: string): string[] {
  return [...new Set([...models, current])].sort();
}

/** An integer token count from the field, or null while it isn't one. */
export function parseContextTokens(text: string): number | null {
  const trimmed = text.trim().replace(/[,\s]/g, "");
  if (!/^\d+$/.test(trimmed)) return null;
  const value = Number(trimmed);
  return Number.isSafeInteger(value) ? value : null;
}

// MARK: Copilot usage (CopilotUsageView.swift)

/** ISO-8601 with or without fractional seconds. */
export function copilotDate(value: string | undefined | null): Date | null {
  if (!value) return null;
  const time = Date.parse(value);
  return Number.isNaN(time) ? null : new Date(time);
}

export function isUsageStale(snapshot: CopilotUsageSnapshot, now = Date.now()): boolean {
  const checked = copilotDate(snapshot.checkedAt);
  if (!snapshot.account || snapshot.error !== undefined || !checked || now - checked.getTime() >= 300_000) return true;
  return snapshot.account.buckets.some((bucket) => {
    const observed = copilotDate(bucket.observedAt);
    if (observed && now - observed.getTime() > 600_000) return true;
    const reset = copilotDate(bucket.resetAt);
    return Boolean(reset && now >= reset.getTime());
  });
}

export function primaryBucket(snapshot: CopilotUsageSnapshot | null | undefined): CopilotQuotaBucket | undefined {
  const buckets = snapshot?.account?.buckets ?? [];
  return buckets.find((bucket) => bucket.id === "premium_interactions") ?? buckets[0];
}

export function bucketTitle(bucket: CopilotQuotaBucket): string {
  switch (bucket.id) {
    case "premium_interactions": return bucket.billingMode === "credits" ? "Included AI-credit budget" : "Premium allowance";
    case "chat": return "Chat allowance";
    case "completions": return "Completions allowance";
    default: return "Copilot allowance";
  }
}

export function bucketUnit(bucket: CopilotQuotaBucket): string | null {
  switch (bucket.billingMode) {
    case "credits": return "AI credits";
    case "requests": return "requests";
    default: return null;
  }
}

/** Copilot amounts round down so a budget never looks less used than it is. */
export function copilotAmount(amount: number, compact = false, locale?: string): string {
  if (amount > 0 && amount < 0.01) {
    return "<" + new Intl.NumberFormat(locale, { minimumFractionDigits: 2, maximumFractionDigits: 2 }).format(0.01);
  }
  if (compact && amount >= 1000) {
    return new Intl.NumberFormat(locale, {
      notation: "compact", minimumFractionDigits: 0, maximumFractionDigits: 1, roundingMode: "floor",
    }).format(amount);
  }
  return new Intl.NumberFormat(locale, { minimumFractionDigits: 0, maximumFractionDigits: 2, roundingMode: "floor" }).format(amount);
}

function decimals(value: number): number {
  const text = String(value);
  if (/e/i.test(text)) return -1;
  const point = text.indexOf(".");
  return point < 0 ? 0 : text.length - point - 1;
}

/** entitlement − remaining in decimal, so binary rounding can't lose a hundredth when formatting down. */
export function usedAmount(entitlement: number, remaining: number): number {
  const places = Math.max(decimals(entitlement), decimals(remaining));
  if (places < 0 || places > 12) return entitlement - remaining;
  const scale = 10 ** places;
  return (Math.round(entitlement * scale) - Math.round(remaining * scale)) / scale;
}

/** "35,577.6 / 1,000,000" (or compact "35.5K / 1M"); null when amounts are missing or inconsistent. */
export function amountRatio(bucket: CopilotQuotaBucket, compact = false, locale?: string): string | null {
  const { remaining, entitlement } = bucket;
  if (bucket.isUnlimited || bucketUnit(bucket) === null || remaining === undefined || entitlement === undefined
    || !Number.isFinite(remaining) || !Number.isFinite(entitlement) || remaining < 0 || entitlement < remaining) return null;
  return `${copilotAmount(usedAmount(entitlement, remaining), compact, locale)} / ${copilotAmount(entitlement, compact, locale)}`;
}

export function percentageSummary(bucket: CopilotQuotaBucket): string | null {
  const percent = bucket.remainingPercent;
  if (percent === undefined || !Number.isFinite(percent)) return null;
  return `${(100 - percent).toFixed(1)}% used / ${percent.toFixed(1)}% remaining`;
}

export function bucketSummary(bucket: CopilotQuotaBucket, locale?: string): string {
  if (bucket.isUnlimited) return `Unlimited ${bucketTitle(bucket).toLowerCase()}`;
  const ratio = amountRatio(bucket, false, locale);
  const unit = bucketUnit(bucket);
  if (ratio && unit) return `${ratio} ${unit} used`;
  if (bucket.billingMode === "credits") return "AI-credit amounts unavailable";
  return percentageSummary(bucket) ?? `${bucketTitle(bucket)}: used amount unavailable`;
}

export function billingText(bucket: CopilotQuotaBucket): string {
  return bucket.billingMode === "credits" ? "Token / AI-credit billing; these are not prompt counts."
    : bucket.billingMode === "requests" ? "Request-based billing" : "Billing units not reported";
}

export function overageAllowedText(bucket: CopilotQuotaBucket): string {
  return bucket.overageAllowed === undefined
    ? "Additional usage: not reported"
    : `Additional usage: ${bucket.overageAllowed ? "enabled" : "disabled"}`;
}

export function overageText(bucket: CopilotQuotaBucket, locale?: string): string | null {
  if (bucket.overage === undefined) return null;
  if (bucket.overage === 0) return "No additional usage reported consumed";
  const units = bucket.billingMode === "requests" ? "requests" : "billing units";
  return `Additional usage consumed: ${new Intl.NumberFormat(locale).format(bucket.overage)} ${units}`;
}

/** The toolbar's compact usage text (CopilotUsageModel.headerText). */
export function usageHeaderText(snapshot: CopilotUsageSnapshot | null, failed: boolean, now = Date.now(), locale?: string): string {
  const bucket = primaryBucket(snapshot);
  if (!snapshot || !bucket) return "--";
  if (failed || isUsageStale(snapshot, now)) return "Stale";
  if (bucket.isUnlimited) return "Unlimited";
  const ratio = amountRatio(bucket, true, locale);
  if (ratio) return ratio;
  if (bucket.billingMode === "credits") return "--";
  const percent = bucket.remainingPercent;
  if (percent === undefined || !Number.isFinite(percent)) return "--";
  return `${(100 - percent).toFixed(1)}%`;
}

/** 2 s while the Mac refreshes the quota, else 60 s. */
export function usagePollDelay(snapshot: CopilotUsageSnapshot | null): number {
  return snapshot?.isRefreshing ? 2000 : 60000;
}

// MARK: Memory (CantripMemoryView.swift)

export const MEMORY_CATEGORY_TITLES: Record<MemoryCategory, string> = {
  core: "Core memory", notes: "Saved notes", sessions: "Session history",
};

export function memoryName(entry: Pick<MemoryEntry, "id">): string {
  const parts = entry.id.split("/").filter(Boolean);
  return parts[parts.length - 1] ?? entry.id;
}

export function memoryTitle(entry: Pick<MemoryEntry, "id">): string {
  switch (entry.id) {
    case "MEMORY.md": return "Environment & conventions";
    case "USER.md": return "About you";
    default: return memoryName(entry);
  }
}

export function memoryCatalogPath(query: string, after?: string | null): string {
  let path = `/api/v1/memory?q=${encodeURIComponent(query)}`;
  if (after != null) path += `&after=${encodeURIComponent(after)}`;
  return path;
}

export function memoryDocumentPath(id: string, offset: number, revision?: string | null): string {
  let path = `/api/v1/memory/document?id=${encodeURIComponent(id)}&offset=${offset}`;
  if (revision != null) path += `&revision=${encodeURIComponent(revision)}`;
  return path;
}

/** A page's cursor must be its last document and must move forward. */
export function validCatalogPage(value: MemoryCatalog, cursor: string | null): boolean {
  if (value.nextCursor === undefined || value.nextCursor === null) return true;
  return value.nextCursor === value.documents[value.documents.length - 1]?.id && value.nextCursor !== cursor;
}

/** Appends a "Load more files" page (skipping repeats), or replaces the list. */
export function mergeCatalog(previous: MemoryCatalog | null, value: MemoryCatalog, more: boolean): MemoryCatalog {
  const documents = more ? [...(previous?.documents ?? [])] : [];
  const existing = new Set(documents.map((entry) => entry.id));
  for (const entry of value.documents) if (!existing.has(entry.id)) documents.push(entry);
  return { enabled: value.enabled, exists: value.exists, documents, nextCursor: value.nextCursor };
}

export function memoryEntriesByCategory(catalog: MemoryCatalog): { category: MemoryCategory; title: string; entries: MemoryEntry[] }[] {
  return (["core", "notes", "sessions"] as const)
    .map((category) => ({ category, title: MEMORY_CATEGORY_TITLES[category], entries: catalog.documents.filter((entry) => entry.category === category) }))
    .filter((group) => group.entries.length > 0);
}

/** The page must be the one asked for, move forward within the file, and keep the file's revision. */
export function validMemoryPage(page: MemoryPage, id: string, offset: number, revision: string | null): boolean {
  return page.document.id === id && page.offset === offset
    && (page.nextOffset === undefined || (page.nextOffset > offset && page.nextOffset <= page.document.bytes))
    && (revision === null || revision === page.revision);
}

export type ReaderDirection = "reload" | "previous" | "next";

/** A ``` or ~~~ code block a memory page leaves open (CantripMemoryMarkdown.Fence). */
export interface CodeFence {
  marker: "`" | "~";
  count: number;
}

export interface ReaderState {
  page: MemoryPage | null;
  pageIndex: number;
  /** Start offset of every page reached so far (Previous walks back through them). */
  offsets: number[];
  /** The code block each page reached so far starts inside. */
  fences: (CodeFence | null)[];
  /** The shown page's entry in `fences`. */
  pageFence: CodeFence | null;
}

export const EMPTY_READER: ReaderState = { page: null, pageIndex: 0, offsets: [0], fences: [null], pageFence: null };

export interface ReaderRequest {
  offset: number;
  index: number;
  revision: string | null;
  fence?: CodeFence | null;
}

/** What to fetch for Reload / Previous / Next (CantripMemoryReaderModel.load), or null when there's nowhere to go. */
export function readerRequest(state: ReaderState, direction: ReaderDirection): ReaderRequest | null {
  switch (direction) {
    case "reload": return { offset: 0, index: 0, revision: null, fence: null };
    case "previous":
      if (state.pageIndex <= 0) return null;
      return {
        offset: state.offsets[state.pageIndex - 1], index: state.pageIndex - 1, revision: state.page?.revision ?? null,
        fence: state.fences[state.pageIndex - 1] ?? null,
      };
    case "next": {
      const page = state.page;
      const next = page?.nextOffset;
      if (!page || next === undefined) return null;
      return {
        offset: next, index: state.pageIndex + 1, revision: page.revision,
        fence: codeFenceAfter(page.text, state.fences[state.pageIndex] ?? null),
      };
    }
  }
}

export function readerApply(state: ReaderState, direction: ReaderDirection, request: { offset: number; index: number; fence?: CodeFence | null }, page: MemoryPage): ReaderState {
  const offsets = direction === "reload" ? [0] : [...state.offsets];
  const fences = direction === "reload" ? [null] : [...state.fences];
  if (request.index === offsets.length) offsets.push(request.offset);
  const fence = request.fence ?? null;
  if (request.index === fences.length) fences.push(fence);
  else fences[request.index] = fence;
  return { page: alignMemoryPage(page), pageIndex: request.index, offsets, fences, pageFence: fence };
}

/**
 * Ends a page that would split a line at its last line break, so each 16 KiB page renders as
 * Markdown on its own; the next page starts at the cut (the host accepts any byte offset).
 */
export function alignMemoryPage(page: MemoryPage): MemoryPage {
  if (page.nextOffset === undefined || page.text.endsWith("\n")) return page;
  const cut = page.text.lastIndexOf("\n");
  if (cut < 0) return page;
  const text = page.text.slice(0, cut + 1);
  return { ...page, text, nextOffset: page.offset + utf8(text).length };
}

/** The ``` or ~~~ code block still open after `text`. */
export function codeFenceAfter(text: string, open: CodeFence | null): CodeFence | null {
  let fence = open;
  for (const line of text.split(/\r\n|\r|\n/)) {
    const trimmed = line.replace(/^[ \t]+/, "");
    const marker = trimmed[0];
    if (marker !== "`" && marker !== "~") continue;
    let count = 0;
    while (trimmed[count] === marker) count++;
    if (count < 3) continue;
    if (fence) {
      if (marker === fence.marker && count >= fence.count && trimmed.slice(count).trim() === "") fence = null;
    } else {
      fence = { marker, count };
    }
  }
  return fence;
}

/** The Markdown to render for a page that may start inside a code block. */
export function renderableMemory(text: string, fence: CodeFence | null): string {
  return fence ? `${fence.marker.repeat(fence.count)}\n${text}` : text;
}

/** "1234 / 2200 characters" for MEMORY.md when the whole file is one page. */
export function memoryCharacterCount(page: MemoryPage): { text: string; over: boolean } | null {
  const cap = page.document.characterLimit;
  if (cap === undefined || page.offset !== 0 || page.nextOffset !== undefined) return null;
  const count = graphemeCount(page.text);
  return { text: `${count} / ${cap} characters`, over: count > cap };
}

// MARK: GitHub builds (GitHubBuildsView.swift)

export interface BuildEntry {
  repository: GitHubBuildRepository;
  job: GitHubBuildJob;
}

/** CantripBuildQueueReadiness, in queue order. */
export const QueueReadiness = { Ready: 0, RunnerBusy: 1, Blocked: 2, Unknown: 3 } as const;
export type QueueReadiness = (typeof QueueReadiness)[keyof typeof QueueReadiness];

export interface BuildQueueItem {
  entry: BuildEntry;
  position: number;
  isUpNext: boolean;
}

function isoDate(value: string | undefined): Date | null {
  return copilotDate(value);
}

export function repositoryCheckedDate(repository: GitHubBuildRepository): Date | null {
  return isoDate(repository.checkedAt);
}

export function repositoryIsStale(repository: GitHubBuildRepository, now = Date.now()): boolean {
  if (repository.warning !== undefined) return true;
  const checked = repositoryCheckedDate(repository);
  return checked ? now - checked.getTime() > 120_000 : true;
}

export function jobIsRunning(job: GitHubBuildJob): boolean {
  return job.assignment === "assigned" && job.status === "in_progress";
}

export function jobStatusTitle(job: GitHubBuildJob): string {
  if (job.assignment === "workflow") return "Workflow waiting";
  switch (job.status) {
    case "in_progress": return jobIsRunning(job) ? "Running" : "Awaiting runner";
    case "queued": return "Queued";
    case "waiting": return "Waiting";
    case "pending": return "Pending";
    case "requested": return "Requested";
    default: return capitalized(job.status.replace(/_/g, " "));
  }
}

function byCreated(a: { created: string; id: string }, b: { created: string; id: string }): number {
  if (a.created !== b.created) return a.created < b.created ? -1 : 1;
  return a.id < b.id ? -1 : a.id > b.id ? 1 : 0;
}

/** Every job across repositories, oldest workflow first. */
export function buildEntries(snapshot: GitHubBuildSnapshot): BuildEntry[] {
  return snapshot.repositories
    .flatMap((repository) => repository.jobs.map((job) => ({ repository, job })))
    .sort((a, b) => byCreated({ created: a.job.createdAt, id: a.job.id }, { created: b.job.createdAt, id: b.job.id }));
}

export function snapshotIsComplete(snapshot: GitHubBuildSnapshot, now = Date.now()): boolean {
  return snapshot.error === undefined && snapshot.repositories.length > 0
    && snapshot.repositories.every((repository) => !repositoryIsStale(repository, now));
}

export function queueReadiness(entry: BuildEntry, now = Date.now()): QueueReadiness {
  if (repositoryIsStale(entry.repository, now)) return QueueReadiness.Unknown;
  if (!["assigned", "eligible"].includes(entry.job.assignment) || !["queued", "in_progress"].includes(entry.job.status)
    || entry.repository.runnerStatus !== "online") return QueueReadiness.Blocked;
  return entry.repository.busy || entry.repository.jobs.some(jobIsRunning) ? QueueReadiness.RunnerBusy : QueueReadiness.Ready;
}

export function queueReason(entry: BuildEntry, now = Date.now()): string {
  switch (queueReadiness(entry, now)) {
    case QueueReadiness.Ready: return `Runner available: ${entry.repository.runner}`;
    case QueueReadiness.RunnerBusy: return `Waiting for ${entry.repository.runner} to finish its current work`;
    case QueueReadiness.Unknown: return "Queue position is provisional; runner data is stale or unavailable";
    case QueueReadiness.Blocked:
      if (entry.job.assignment === "workflow") return "Waiting for workflow jobs; runner eligibility is not yet known";
      if (entry.repository.runnerStatus !== "online") {
        return `Runner ${entry.repository.runner} is ${entry.repository.runnerStatus}; cannot predict its start`;
      }
      return "Waiting on GitHub; approval, concurrency, or dependencies may need to clear";
  }
}

/** One estimated queue across all apps: available runners, busy runners, then other waits; oldest first. */
export function buildQueue(snapshot: GitHubBuildSnapshot, canEstimate = true, now = Date.now()): BuildQueueItem[] {
  const pending = buildEntries(snapshot)
    .filter((entry) => !jobIsRunning(entry.job) && entry.job.status !== "completed")
    .map((entry) => ({ entry, readiness: queueReadiness(entry, now) }))
    .sort((a, b) => a.readiness - b.readiness
      || byCreated({ created: a.entry.job.createdAt, id: a.entry.job.id }, { created: b.entry.job.createdAt, id: b.entry.job.id }));
  const nextID = canEstimate && snapshotIsComplete(snapshot, now)
    ? pending.find((item) => item.readiness === QueueReadiness.Ready || item.readiness === QueueReadiness.RunnerBusy)?.entry.job.id
    : undefined;
  return pending.map((item, index) => ({ entry: item.entry, position: index + 1, isUpNext: item.entry.job.id === nextID }));
}

/** Only https://github.com/<repository>/actions/runs/… links open. */
export function githubURL(entry: BuildEntry): string | null {
  let url: URL;
  try { url = new URL(entry.job.url); } catch { return null; }
  if (url.protocol !== "https:" || url.hostname !== "github.com" || url.username || url.password || url.port) return null;
  if (!decodeURIComponent(url.pathname).startsWith(`/${entry.repository.repository}/actions/runs/`)) return null;
  return url.href;
}

export function assignmentText(entry: BuildEntry): string {
  switch (entry.job.assignment) {
    case "assigned": return `Runner: ${entry.repository.runner}`;
    case "eligible": return `Eligible for ${entry.repository.runner}; not yet assigned`;
    default: return "Repository workflow; runner eligibility not yet known";
  }
}

export function runnerStatusText(repository: GitHubBuildRepository, now = Date.now()): string {
  return repositoryIsStale(repository, now)
    ? "Status unavailable / stale"
    : `${capitalized(repository.runnerStatus)} - ${repository.busy ? "Busy" : "Idle"}`;
}

/** 3 s while the Mac refreshes GitHub, else 10 s. */
export function buildsPollDelay(snapshot: GitHubBuildSnapshot | null): number {
  return snapshot?.isRefreshing ? 3000 : 10000;
}

// MARK: Maintenance (CantripMaintenanceView.swift)

export const MAINTENANCE_ACTION_INFO: Record<MaintenanceAction, { title: string; detail: string }> = {
  check: {
    title: "Check for Updates",
    detail: "Fetch the latest origin/main commits without changing source or restarting.",
  },
  update: {
    title: "Update & Rebuild",
    detail: "Fast-forward the Mac's clean main branch, then build and sign Cantrip. Local edits are never stashed or discarded. Restart separately to activate the new build.",
  },
  rebuild: {
    title: "Rebuild Current Source",
    detail: "Build and sign the source currently on the Mac, including local edits, without pulling updates. Restart separately to activate it.",
  },
  restart: {
    title: "Restart Cantrip",
    detail: "Briefly disconnect all remote clients and reopen Cantrip. The Mac will refuse if any tab, queue, or shell command is busy.",
  },
};

/** What each action does on a Mac that installed Cantrip from a release's disk image. */
export const RELEASE_MAINTENANCE_ACTION_INFO: Record<MaintenanceAction, { title: string; detail: string }> = {
  ...MAINTENANCE_ACTION_INFO,
  check: {
    title: "Check for Updates",
    detail: "Look for a newer Cantrip release on GitHub without downloading or restarting.",
  },
  update: {
    title: "Download Update",
    detail: "Download the newest Cantrip release from GitHub and check Apple's notarization. Running tabs aren't touched. Restart separately to install it.",
  },
};

export function maintenanceActionInfo(action: MaintenanceAction, snapshot: MaintenanceSnapshot | null): { title: string; detail: string } {
  return (snapshot?.install === "release" ? RELEASE_MAINTENANCE_ACTION_INFO : MAINTENANCE_ACTION_INFO)[action];
}

/** The actions the Mac offers: a release install has nothing to rebuild. */
export function maintenanceActions(snapshot: MaintenanceSnapshot | null): readonly MaintenanceAction[] {
  return snapshot?.actions?.filter((action) => MAINTENANCE_ACTIONS.includes(action)) ?? MAINTENANCE_ACTIONS;
}

export function maintenanceJobRunning(job: MaintenanceJob | undefined | null): boolean {
  return Boolean(job && job.finishedAt === undefined);
}

export function canStartMaintenance(action: MaintenanceAction, state: {
  snapshot: MaintenanceSnapshot | null; isRequesting: boolean; pending: MaintenanceRequest | null; error: string | null;
}): boolean {
  const { snapshot } = state;
  if (state.isRequesting || state.pending || state.error !== null || !snapshot || !snapshot.available
    || maintenanceJobRunning(snapshot.job)) return false;
  if (action === "update" && (snapshot.localChanges === true || (snapshot.branch !== undefined && snapshot.branch !== "main"))) return false;
  if (action === "restart" && snapshot.installedBuild === undefined) return false;
  if (!maintenanceActions(snapshot).includes(action)) return false;
  // Downloading a release touches no running work.
  return action === "check" || (action === "update" && snapshot.install === "release") || snapshot.busySessions === 0;
}

/** 3 s while a job runs or a request awaits its receipt, else 15 s. */
export function maintenancePollDelay(snapshot: MaintenanceSnapshot | null, pending: MaintenanceRequest | null): number {
  return maintenanceJobRunning(snapshot?.job) || pending ? 3000 : 15000;
}

/** A definite rejection (4xx, nothing sent) clears the saved request; an uncertain one keeps its ID for a safe retry. */
export function clearsPendingMaintenance(error: unknown): boolean {
  if (error instanceof NotSentError) return true;
  const status = errorStatus(error);
  return status !== undefined && status >= 400 && status < 500;
}

/** `CantripRemoteError.notSent`. */
export class NotSentError extends Error {
  constructor(message: string) {
    super(`${message} The request was not sent. Check the connection and try again.`);
  }
}

export function isMaintenanceRequest(value: unknown): value is MaintenanceRequest {
  const request = value as Partial<MaintenanceRequest> | null;
  return typeof request === "object" && request !== null && typeof request.id === "string" && typeof request.revision === "string"
    && (request.action === "check" || request.action === "update" || request.action === "rebuild" || request.action === "restart");
}

export function busySessionsText(count: number): string {
  return `${count} busy Mac tab(s) or Home task(s). Builds and restart wait until they finish.`;
}

/** The connected Mac's host for the maintenance header (CantripRemoteModel.endpointHost). */
export function endpointHost(route: string, server: string): string {
  const inner = /\(([^()]+)\)\s*$/.exec(route)?.[1];
  return inner || server || route || "Not configured";
}

// MARK: Mac access and View Mac (CantripMacAccess.swift)

export function permissionStateLabel(state: MacPermissionState | string): string {
  switch (state) {
    case "granted": return "Granted";
    case "notGranted": return "Not granted";
    case "restartRequired": return "Reopen Cantrip on the Mac";
    case "needsAttention": return "Needs attention";
    case "checkedWhenUsed": return "Checked when Cantrip reads credentials";
    case "localBiometricsAvailable": return "Available on the Mac only";
    case "localPasswordRequired": return "Authenticate on the Mac";
    default: return "Check on Mac";
  }
}

/** Typed text is limited to 4096 UTF-8 bytes per input command. */
export const DESKTOP_TEXT_LIMIT = 4096;
export const DESKTOP_KEY_BUTTONS = ["return", "tab", "escape", "delete", "left", "right", "up", "down"] as const;
const MAX_FRAME_BYTES = 8 * 1024 * 1024;

/** AAD for a frame: "cantrip-desktop|<leaseID>|<frameID>|<displayID>|<width>|<height>" (IDs as the Mac sent them). */
export function frameAdditionalData(leaseID: string, frameID: string, displayID: number, width: number, height: number): string {
  return `cantrip-desktop|${leaseID}|${frameID}|${displayID}|${width}|${height}`;
}

/** AAD for an input command: "cantrip-desktop|<leaseID>|input|<sequence>". */
export function inputAdditionalData(leaseID: string, sequence: number): string {
  return `cantrip-desktop|${leaseID}|input|${sequence}`;
}

export function decodeBase64(value: string): Uint8Array<ArrayBuffer> {
  const binary = atob(value);
  const bytes = new Uint8Array(binary.length);
  for (let index = 0; index < binary.length; index++) bytes[index] = binary.charCodeAt(index);
  return bytes;
}

export function encodeBase64(bytes: Uint8Array): string {
  let result = "";
  for (let index = 0; index < bytes.length; index += 0x8000) {
    result += String.fromCharCode(...bytes.subarray(index, index + 0x8000));
  }
  return btoa(result);
}

function utf8(text: string): Uint8Array<ArrayBuffer> {
  return new TextEncoder().encode(text) as Uint8Array<ArrayBuffer>;
}

/** The lease's base64 AES-256 key (exactly 32 bytes) as a WebCrypto key. */
export async function importDesktopKey(base64: string): Promise<CryptoKey> {
  let raw: Uint8Array<ArrayBuffer>;
  try { raw = decodeBase64(base64); } catch { throw new InvalidResponseError(); }
  if (raw.length !== 32) throw new InvalidResponseError();
  return crypto.subtle.importKey("raw", raw, "AES-GCM", false, ["encrypt", "decrypt"]);
}

/** CryptoKit's AES.GCM "combined" form: nonce[12] ‖ ciphertext ‖ tag[16]. */
export async function sealCombined(key: CryptoKey, plaintext: Uint8Array<ArrayBuffer>, additionalData: string,
  nonce: Uint8Array<ArrayBuffer> = crypto.getRandomValues(new Uint8Array(12))): Promise<Uint8Array<ArrayBuffer>> {
  const sealed = new Uint8Array(await crypto.subtle.encrypt({ name: "AES-GCM", iv: nonce, additionalData: utf8(additionalData) }, key, plaintext));
  const combined = new Uint8Array(nonce.length + sealed.length);
  combined.set(nonce);
  combined.set(sealed, nonce.length);
  return combined;
}

export async function openCombined(key: CryptoKey, combined: Uint8Array<ArrayBuffer>, additionalData: string): Promise<Uint8Array<ArrayBuffer>> {
  if (combined.length < 28) throw new InvalidResponseError();
  try {
    return new Uint8Array(await crypto.subtle.decrypt(
      { name: "AES-GCM", iv: combined.slice(0, 12), additionalData: utf8(additionalData) }, key, combined.slice(12)));
  } catch {
    throw new InvalidResponseError();
  }
}

/** A frame's JPEG bytes (CantripDesktopFrame.decrypt), authenticated against this lease, frame and display. */
export async function decryptDesktopFrame(key: CryptoKey, leaseID: string, frame: DesktopFrame): Promise<Uint8Array<ArrayBuffer>> {
  const valid = (value: number) => Number.isInteger(value) && value >= 1 && value <= 8192;
  if (!valid(frame.width) || !valid(frame.height) || frame.encryptedJPEG.length > Math.ceil(MAX_FRAME_BYTES / 3) * 4) {
    throw new InvalidResponseError();
  }
  let encrypted: Uint8Array<ArrayBuffer>;
  try { encrypted = decodeBase64(frame.encryptedJPEG); } catch { throw new InvalidResponseError(); }
  if (encrypted.length > MAX_FRAME_BYTES) throw new InvalidResponseError();
  return openCombined(key, encrypted, frameAdditionalData(leaseID, frame.id, frame.display.id, frame.width, frame.height));
}

/** The command's JSON with absent fields omitted (Swift's JSONEncoder skips nil optionals). */
export function desktopCommandJSON(command: DesktopCommand): string {
  const value: Record<string, unknown> = { frameID: command.frameID, kind: command.kind };
  if (command.x !== undefined) value.x = command.x;
  if (command.y !== undefined) value.y = command.y;
  if (command.text !== undefined) value.text = command.text;
  if (command.key !== undefined) value.key = command.key;
  if (command.delta !== undefined) value.delta = command.delta;
  return JSON.stringify(value);
}

/** base64(combined AES-GCM of the command JSON), bound to this lease and sequence number. */
export async function encryptDesktopCommand(key: CryptoKey, leaseID: string, sequence: number, command: DesktopCommand,
  nonce?: Uint8Array<ArrayBuffer>): Promise<string> {
  return encodeBase64(await sealCombined(key, utf8(desktopCommandJSON(command)), inputAdditionalData(leaseID, sequence), nonce));
}

/** A pointer position as 0…1 of the shown frame. */
export function normalizedPoint(clientX: number, clientY: number, rect: { left: number; top: number; width: number; height: number }): { x: number; y: number } | null {
  if (!(rect.width > 0) || !(rect.height > 0)) return null;
  const clamp = (value: number) => Math.min(1, Math.max(0, value));
  return { x: clamp((clientX - rect.left) / rect.width), y: clamp((clientY - rect.top) / rect.height) };
}

// MARK: Usage limit fallback (CantripUsageFallbackSection)
// Each backup is a backend with the model and effort it runs, and a backend can be listed again with another
// model, so the editor addresses backups by their position in the chain, never by backend.

/** The chain's backends in the order tried (a backend twice when it's listed twice); older Macs send only `backend`. */
export function usageFallbackChain(value: UsageFallbackSnapshot): string[] {
  return value.entries?.map((entry) => entry.backend) ?? value.backends ?? (value.backend ? [value.backend] : []);
}

/** The chain as backups, without the read-only fields; a Mac from before backup models runs each one's defaults. */
export function usageFallbackEntries(value: UsageFallbackSnapshot): UsageFallbackEntryChange[] {
  return value.entries
    ? value.entries.map((entry) => ({ backend: entry.backend, model: entry.model ?? "", effort: entry.effort ?? "" }))
    : usageFallbackChain(value).map((backend) => ({ backend, model: "", effort: "" }));
}

/** Whether the Mac takes a backend more than once with different models: Macs from before per-model backups
 * send no `limitedModels` or `primaryChoice`, and refuse a backend listed twice. */
export function usageFallbackPerModel(value: UsageFallbackSnapshot): boolean {
  return Boolean(value.entries) && (Array.isArray(value.limitedModels) || Boolean(value.primaryChoice));
}

/** Backends a backup can run on: the listed choices, and the Mac's own backend to list again with another model. */
export function usageFallbackChoices(value: UsageFallbackSnapshot): UsageFallbackChoice[] {
  const primary = usageFallbackPerModel(value) ? value.primaryChoice : null;
  return primary && !value.choices.some((choice) => choice.id === primary.id) ? [...value.choices, primary] : value.choices;
}

function fallbackChoice(value: UsageFallbackSnapshot, backend: string): UsageFallbackChoice | undefined {
  return usageFallbackChoices(value).find((choice) => choice.id === backend);
}

/** The model a backup on `backend` runs: its own, or the one its default runs ("" when only the CLI knows it). */
export function usageFallbackRuns(value: UsageFallbackSnapshot, backend: string, model: string): string {
  return model || fallbackChoice(value, backend)?.defaultModelID || "";
}

/** Models already taken on `backend`: the ones its other backups run (all but the one at `except`), and the
 * Mac's own model on the Mac's own backend. */
export function usageFallbackTaken(value: UsageFallbackSnapshot, backend: string, except?: number): Set<string> {
  const taken = new Set(usageFallbackEntries(value).flatMap((entry, index) =>
    index !== except && entry.backend === backend ? [usageFallbackRuns(value, backend, entry.model)] : []));
  if (backend === value.primary) taken.add(usageFallbackRuns(value, backend, ""));
  return taken;
}

/** The model a new backup on `backend` would run that the chain doesn't have yet: its default ("") first, then
 * the first of its models not taken; undefined when none is free. Before per-model backups, a backend is
 * listed once. */
export function usageFallbackFreeModel(value: UsageFallbackSnapshot, backend: string): string | undefined {
  if (!usageFallbackPerModel(value)) return usageFallbackChain(value).includes(backend) ? undefined : "";
  const taken = usageFallbackTaken(value, backend);
  if (!taken.has(usageFallbackRuns(value, backend, ""))) return "";
  return fallbackChoice(value, backend)?.models?.map((model) => model.id).find((id) => !taken.has(id));
}

/** "Add a backup": each backend with a free model, the one a new backup on it would run, and its name ("<backend>
 * with another model" when it's already in the chain or is the Mac's own). A Mac from before the chain takes
 * only one backup. */
export function usageFallbackAddable(value: UsageFallbackSnapshot): { id: string; label: string; model: string }[] {
  const chain = usageFallbackChain(value);
  if (!value.entries && !value.backends && chain.length) return [];
  return usageFallbackChoices(value).flatMap((choice) => {
    const model = usageFallbackFreeModel(value, choice.id);
    if (model === undefined) return [];
    const again = choice.id === value.primary || chain.includes(choice.id);
    return [{ id: choice.id, label: again ? `${choice.id} with another model` : choice.label, model }];
  });
}

/** The request that saves `entries` as the whole chain: `entries` where the Mac sends them, else its order
 * (`backends`), else the first backup of a Mac from before the chain (`backend`). */
export function usageFallbackSave(value: UsageFallbackSnapshot, entries: UsageFallbackEntryChange[]): UsageFallbackRequest {
  if (value.entries) {
    return { revision: value.revision, entries: entries.map(({ backend, model, effort }) => ({ backend, model, effort })) };
  }
  return value.backends
    ? { revision: value.revision, backends: entries.map((entry) => entry.backend) }
    : { revision: value.revision, backend: entries[0]?.backend ?? "" };
}

/** Adds a backup on `backend` running its free model; null when it has none. */
export function usageFallbackAdd(value: UsageFallbackSnapshot, backend: string): UsageFallbackRequest | null {
  const model = usageFallbackFreeModel(value, backend);
  return model === undefined ? null : usageFallbackSave(value, [...usageFallbackEntries(value), { backend, model, effort: "" }]);
}

/** The list moved one step: `offset` -1 tries `index` earlier, 1 later. */
export function usageFallbackMoved<T>(chain: T[], index: number, offset: -1 | 1): T[] {
  const next = [...chain];
  const target = index + offset;
  if (index < 0 || index >= next.length || target < 0 || target >= next.length) return next;
  [next[index], next[target]] = [next[target], next[index]];
  return next;
}

/** Tries the backup at `index` one step earlier (-1) or later (1). */
export function usageFallbackMove(value: UsageFallbackSnapshot, index: number, offset: -1 | 1): UsageFallbackRequest {
  return usageFallbackSave(value, usageFallbackMoved(usageFallbackEntries(value), index, offset));
}

/** Removes the backup at `index`, keeping the others in order. */
export function usageFallbackRemove(value: UsageFallbackSnapshot, index: number): UsageFallbackRequest {
  return usageFallbackSave(value, usageFallbackEntries(value).filter((_, other) => other !== index));
}

/** Sets the model and effort of the backup at `index` ("" = its default), keeping the others. */
export function usageFallbackModelChange(value: UsageFallbackSnapshot, index: number, model: string, effort: string): UsageFallbackRequest {
  return usageFallbackSave(value, usageFallbackEntries(value).map((entry, other) => (other === index ? { ...entry, model, effort } : entry)));
}

/** The backup at `index` ("" model or effort = its default). */
export function usageFallbackEntry(value: UsageFallbackSnapshot, index: number): UsageFallbackEntryChange {
  return usageFallbackEntries(value)[index] ?? { backend: "", model: "", effort: "" };
}

/** Whether the Mac skips the backup at `index`: its own backend running its own model (or, before per-model
 * backups, its own backend at all). */
export function usageFallbackSkipped(value: UsageFallbackSnapshot, index: number): boolean {
  const entry = usageFallbackEntry(value, index);
  if (!entry.backend || entry.backend !== value.primary) return false;
  if (!usageFallbackPerModel(value)) return true;
  return usageFallbackRuns(value, entry.backend, entry.model) === usageFallbackRuns(value, entry.backend, "");
}

/** The backup's name: the Mac's label for it ("Antigravity · Gemini 3.8 Flash (Medium)"), else its backend's. */
export function usageFallbackLabel(value: UsageFallbackSnapshot, index: number): string {
  const backend = usageFallbackEntry(value, index).backend;
  const name = value.entries?.[index]?.label || fallbackChoice(value, backend)?.label || backend;
  return usageFallbackSkipped(value, index) ? `${name} (skipped: the Mac's backend)` : name;
}

/** "at its limit until 8:00 PM" while the backup's backend or model is at its limit, else null. */
export function usageFallbackLimitNote(value: UsageFallbackSnapshot, index: number): string | null {
  const until = value.entries?.[index]?.limitedUntilLabel;
  return until ? `at its limit until ${until}` : null;
}

/** The model picker for the backup at `index`: "Default" while it's free or chosen, the backend's models other
 * backups on it (and the Mac itself, on its own backend) don't run, and the chosen one even when it's no longer
 * offered. Undefined when the Mac doesn't take backup models or the backend always runs its default. */
export function usageFallbackModelOptions(value: UsageFallbackSnapshot, index: number): { value: string; label: string }[] | undefined {
  const entry = usageFallbackEntries(value)[index];
  const choice = value.entries && entry ? fallbackChoice(value, entry.backend) : undefined;
  if (!entry || !choice?.models) return undefined;
  const taken = usageFallbackTaken(value, entry.backend, index);
  const options: { value: string; label: string }[] = [];
  if (!entry.model || !taken.has(usageFallbackRuns(value, entry.backend, ""))) {
    options.push({ value: "", label: choice.defaultModel ? `Default (${choice.defaultModel})` : "Default model" });
  }
  for (const model of choice.models) {
    if (model.id === entry.model || !taken.has(model.id)) options.push({ value: model.id, label: model.label });
  }
  if (entry.model && !choice.models.some((model) => model.id === entry.model)) {
    options.push({ value: entry.model, label: `${entry.model} (not offered now)` });
  }
  return options;
}

/** Efforts for the backup's chosen model, or its default model's. */
export function usageFallbackEfforts(value: UsageFallbackSnapshot, index: number): string[] {
  const entry = usageFallbackEntries(value)[index];
  const choice = entry ? fallbackChoice(value, entry.backend) : undefined;
  if (!entry || !choice) return [];
  return (entry.model ? choice.models?.find((item) => item.id === entry.model)?.efforts : choice.defaultEfforts) ?? [];
}

/** Every limit in force: whole backends ("Copilot until 5:00 AM") and model quotas ("Antigravity Gemini 4 Argon
 * until 8:00 PM"). "Try every backend again" clears them all. */
export function usageFallbackLimits(value: UsageFallbackSnapshot): string[] {
  return [
    ...value.limited.map((entry) => `${entry.backend} until ${entry.untilLabel}`),
    ...(value.limitedModels ?? []).map((entry) => `${entry.backend} ${entry.label} until ${entry.untilLabel}`),
  ];
}

/** The status line under the backups (CantripUsageFallback.status). */
export function usageFallbackStatus(value: UsageFallbackSnapshot): string {
  const limits = usageFallbackLimits(value);
  if (limits.length) return `At its usage limit: ${limits.join(", ")}.`;
  if (!usageFallbackChain(value).length) return "Off: a usage limit stops the run with the error.";
  return "New messages from every tab move there until the limit resets."
    + (usageFallbackPerModel(value) ? " Where a backend's models have their own limits, only that model is skipped." : "")
    + " Council seats and Private Local tabs don't switch.";
}

/** ClaudeLimitWindow.title. */
export function claudeWindowTitle(window: ClaudeLimitWindow): string {
  switch (window.id) {
    case "five_hour": return "5-hour session";
    case "seven_day": return "Weekly limit";
    case "seven_day_opus": return "Weekly Opus limit";
    case "seven_day_sonnet": return "Weekly Sonnet limit";
    default: return "Claude limit";
  }
}

export function claudeWindowExhausted(window: ClaudeLimitWindow): boolean {
  return window.lockedReason !== undefined || window.percentUsed >= 100;
}

/** "warning" at the API's warning or 80%, "critical" when it's full or the API says so. */
export function claudeWindowTone(window: ClaudeLimitWindow): "normal" | "warning" | "critical" {
  if (claudeWindowExhausted(window) || window.severity === "critical") return "critical";
  if (window.severity === "warning" || window.percentUsed >= 80) return "warning";
  return "normal";
}

/** ClaudeUsageState.isStale: older than ten minutes, or a window reset since it was read. */
export function isClaudeUsageStale(state: ClaudeUsageState, now: number): boolean {
  const checked = state.checkedAt ? Date.parse(state.checkedAt) : NaN;
  if (!state.account || Number.isNaN(checked) || now - checked >= 600_000) return true;
  return state.account.windows.some((window) => {
    const reset = window.resetsAt ? Date.parse(window.resetsAt) : NaN;
    return !Number.isNaN(reset) && now >= reset;
  });
}

/** AntigravityLimitBucket.title. */
export function antigravityBucketTitle(bucket: AntigravityLimitBucket): string {
  switch (bucket.window) {
    case "weekly": return "Weekly limit";
    case "5h": case "five_hour": return "5-hour limit";
    default: return bucket.name;
  }
}

export function antigravityBucketUsed(bucket: AntigravityLimitBucket): number {
  return Math.min(100, Math.max(0, 100 - bucket.remainingPercent));
}

/** "warning" from 80% used, "critical" when the window is used up. */
export function antigravityBucketTone(bucket: AntigravityLimitBucket): "normal" | "warning" | "critical" {
  if (bucket.remainingPercent <= 0) return "critical";
  return antigravityBucketUsed(bucket) >= 80 ? "warning" : "normal";
}

/** AntigravityUsageState.isStale: older than ten minutes, or a window reset since it was read. */
export function isAntigravityUsageStale(state: AntigravityUsageState, now: number): boolean {
  const checked = state.checkedAt ? Date.parse(state.checkedAt) : NaN;
  if (!state.account || Number.isNaN(checked) || now - checked >= 600_000) return true;
  return state.account.groups.some((group) => group.buckets.some((bucket) => {
    const reset = bucket.resetsAt ? Date.parse(bucket.resetsAt) : NaN;
    return !Number.isNaN(reset) && now >= reset;
  }));
}

/** CodexLimitWindow.title. */
export function codexWindowTitle(window: CodexLimitWindow): string {
  const minutes = window.windowMinutes;
  let title = "Usage limit";
  if (minutes === 300) title = "5-hour limit";
  else if (minutes === 10_080) title = "Weekly limit";
  else if (minutes !== undefined && minutes >= 40_000) title = "Monthly limit";
  else if (minutes !== undefined && minutes % 1_440 === 0) title = `${minutes / 1_440}-day limit`;
  else if (minutes !== undefined && minutes % 60 === 0) title = `${minutes / 60}-hour limit`;
  return window.limitName ? `${window.limitName} ${title.toLowerCase()}` : title;
}

/** "warning" from 80% used, "critical" when the window is used up. */
export function codexWindowTone(window: CodexLimitWindow): "normal" | "warning" | "critical" {
  if (window.usedPercent >= 100) return "critical";
  return window.usedPercent >= 80 ? "warning" : "normal";
}

/** CodexUsageState.isStale: older than ten minutes, or a window reset since it was read. */
export function isCodexUsageStale(state: CodexUsageState, now: number): boolean {
  const checked = state.checkedAt ? Date.parse(state.checkedAt) : NaN;
  if (!state.account || Number.isNaN(checked) || now - checked >= 600_000) return true;
  return state.account.windows.some((window) => {
    const reset = window.resetsAt ? Date.parse(window.resetsAt) : NaN;
    return !Number.isNaN(reset) && now >= reset;
  });
}

/** A Copilot bucket's meter: "warning" from 80% used (10% left), "critical" when used up. */
export function copilotBucketTone(bucket: CopilotQuotaBucket): "normal" | "warning" | "critical" {
  const remaining = bucket.remainingPercent ?? 100;
  if (remaining <= 0) return "critical";
  return remaining <= 20 ? "warning" : "normal";
}

/** An MCP server's status line (CantripMCPServersView.status). */
export function mcpStatus(server: MCPServer): { text: string; tone: "" | "attention" | "warning" } {
  if (!server.enabled) return { text: "Off", tone: "" };
  if (!server.oauth) return { text: server.credentials ? "Credentials in Mac keychain" : "Ready", tone: "" };
  switch (server.state?.phase) {
    case "ready": {
      const expiry = server.state.expiresAt ? new Date(server.state.expiresAt) : null;
      return {
        text: expiry && !Number.isNaN(expiry.getTime())
          ? `Signed in · token until ${expiry.toLocaleTimeString([], { hour: "numeric", minute: "2-digit" })}`
          : "Signed in",
        tone: "",
      };
    }
    case "connecting": return { text: "Signing in…", tone: "" };
    case "awaitingApproval": return { text: "Waiting for your OK", tone: "attention" };
    case "needsLogin": return { text: "Log in to finish", tone: "attention" };
    case "locked": return { text: "Mac keychain locked", tone: "warning" };
    case "failed": return { text: "Sign-in failed", tone: "warning" };
    default: return { text: "Not signed in", tone: "warning" };
  }
}

// MARK: Skills & Rules (CantripSkills.swift)

export const SKILLS_TITLE = "Skills & Rules";
export const SKILLS_EXPLAINER_LEAD = "Cantrip keeps one skills library and gives every backend the same skills and folder rules. Edit skills on the Mac";
export const SKILLS_EDIT_COMMAND = "cantrip skills edit NAME";
export const SKILLS_UNSUPPORTED = "This Mac's Cantrip doesn't share skills yet. Update Cantrip on the Mac.";

/** A skills payload with its defaults filled in. */
export interface SkillsState {
  library: string;
  backends: string[];
  skills: Required<SkillEntry>[];
  rules: SkillsRule[];
  drift: SkillsDrift[];
  driftCheckedAt: string | null;
  checking: boolean;
  messages?: string[];
}

/** A 200 that isn't a skills payload is `INVALID_RESPONSE`; optional fields get their defaults. */
export function normalizeSkills(value: unknown): SkillsState {
  const raw = value as Partial<SkillsSnapshot> | null;
  if (!raw || !Array.isArray(raw.skills)) throw new InvalidResponseError();
  return {
    library: raw.library ?? "",
    backends: raw.backends ?? [],
    skills: raw.skills.map((skill) => ({
      ...skill, description: skill.description ?? "", enabled: skill.enabled === true,
      backends: skill.backends ?? [], problems: skill.problems ?? [],
    })),
    rules: raw.rules ?? [],
    drift: raw.drift ?? [],
    driftCheckedAt: raw.driftCheckedAt ?? null,
    checking: raw.checking === true,
    messages: raw.messages,
  };
}

/** Every ~2 s while the drift check runs, otherwise no faster than every ~10 s. */
export function skillsPollDelay(snapshot: Pick<SkillsSnapshot, "checking"> | null | undefined): number {
  return snapshot?.checking ? 2000 : 10000;
}

export function skillSeenBy(skill: Pick<SkillEntry, "backends">): string {
  const backends = skill.backends ?? [];
  return backends.length ? `Seen by: ${backends.join(", ")}` : "No backend sees it";
}

export function skillToggleLabel(skill: Pick<SkillEntry, "name" | "enabled">): string {
  return `${skill.name}, ${skill.enabled ? "on" : "off"} for every backend`;
}

export function skillsRuleText(rule: SkillsRule): string {
  const text = `${rule.folder} — ${rule.lines} ${rule.lines === 1 ? "line" : "lines"}`;
  return rule.mirror ? `${text} (mirrored to ${rule.mirror})` : text;
}

/** "just now" under a minute, else `RelativeDateTimeFormatter` (.full, .named): "5 minutes ago", "yesterday". */
export function skillsRelative(date: Date, now = Date.now(), locale?: string): string {
  const seconds = Math.max(0, Math.floor((now - date.getTime()) / 1000));
  if (seconds < 60) return "just now";
  const units: [Intl.RelativeTimeFormatUnit, number][] = [
    ["year", 365 * 86400], ["month", 30 * 86400], ["week", 7 * 86400], ["day", 86400], ["hour", 3600], ["minute", 60],
  ];
  const [unit, size] = units.find(([, size]) => seconds >= size) ?? ["minute", 60];
  return new Intl.RelativeTimeFormat(locale, { numeric: "auto" }).format(-Math.floor(seconds / size), unit);
}

export function skillsDriftStatus(snapshot: Pick<SkillsSnapshot, "checking" | "driftCheckedAt">, now = Date.now(), locale?: string): string {
  if (snapshot.checking) return "Checking…";
  const checked = snapshot.driftCheckedAt ? new Date(snapshot.driftCheckedAt) : null;
  if (!checked || Number.isNaN(checked.getTime())) return "Not checked yet";
  return `Last checked ${skillsRelative(checked, now, locale)}`;
}

/** Drift was checked and found nothing. */
export function skillsDriftClear(snapshot: Pick<SkillsSnapshot, "checking" | "drift" | "driftCheckedAt">): boolean {
  return !snapshot.checking && !(snapshot.drift ?? []).length && Boolean(snapshot.driftCheckedAt);
}

export function skillsDriftSummary(snapshot: Pick<SkillsSnapshot, "drift">): string {
  const count = (snapshot.drift ?? []).length;
  return count === 0 ? "No drift found" : count === 1 ? "1 drift finding" : `${count} drift findings`;
}

export function skillsRelinkSummary(messages: readonly string[]): string {
  return messages.length ? `Relinked: ${messages.join(". ")}` : "Relinked. Everything was already linked.";
}

/** A toggle shows its new state at once; the Mac's answer (or a reload) settles it. */
export function skillsWithEnabled<T extends Pick<SkillsSnapshot, "skills">>(snapshot: T, name: string, enabled: boolean): T {
  return { ...snapshot, skills: snapshot.skills.map((skill) => (skill.name === name ? { ...skill, enabled } : skill)) };
}

/** Connect, or Retry after a sign-in failed (the Mac's reason shows under the server). */
export function mcpConnectLabel(server: MCPServer): string {
  return server.state?.phase === "failed" ? "Retry" : "Connect";
}

/** "Remote · via Cantrip", the way the Mac tags a server. */
export function mcpKind(server: MCPServer): string {
  return [server.remote ? "Remote" : "Local", server.relayed ? "via Cantrip" : null].filter(Boolean).join(" · ");
}

// MARK: Backends (BackendStatus.swift, GET/POST /api/v1/backends)

export const BACKENDS_UNSUPPORTED = "Update Cantrip on the Mac to see backend status.";

/** A failed load or action; an older Mac (404/405) is asked to update. */
export function backendsErrorText(error: unknown): string {
  return isUnsupported(error) ? BACKENDS_UNSUPPORTED : errorText(error);
}

const BACKEND_STATE_LABELS: Record<BackendState, string> = {
  ready: "Ready", signedOut: "Signed out", outOfQuota: "Out of quota", notInstalled: "Not installed", unknown: "Unknown",
};

/** A 200 without a `backends` list is `INVALID_RESPONSE`; entries without an id or name are dropped. */
export function normalizeBackends(value: unknown): BackendsSnapshot {
  const raw = value as Partial<BackendsSnapshot> | null;
  if (!raw || !Array.isArray(raw.backends)) throw new InvalidResponseError();
  const backends = raw.backends.filter((backend): backend is BackendHealth =>
    Boolean(backend) && typeof backend.id === "string" && typeof backend.name === "string");
  return { ...raw, backends };
}

/** The row's state as text (never color alone), toned like an MCP server's status; "Checking…" while a check runs. */
export function backendStatus(backend: Pick<BackendHealth, "state" | "checking">): { text: string; tone: "" | "attention" | "warning" } {
  if (backend.checking) return { text: "Checking…", tone: "" };
  const text = BACKEND_STATE_LABELS[backend.state as BackendState] ?? "Unknown";
  return { text, tone: backend.state === "signedOut" || backend.state === "outOfQuota" ? "warning" : "" };
}

/** A sign-in is under way: its link and code (or its start) are showing, with Cancel. */
export function backendSignInPending(backend: Pick<BackendHealth, "signIn">): boolean {
  const signIn = backend.signIn;
  return Boolean(signIn && (signIn.url || signIn.code || signIn.codeEntry || signIn.startedAt));
}

/** Sign in is offered when the CLI is signed out, couldn't be checked or says it isn't signed in. */
export function backendOffersSignIn(backend: Pick<BackendHealth, "state" | "signedIn" | "signIn">): boolean {
  if (backend.state === "notInstalled" || !backend.signIn || backendSignInPending(backend)) return false;
  return backend.state === "signedOut" || backend.state === "unknown" || backend.signedIn === false;
}

/** A device sign-in's link and code are showing; their box carries the instructions. */
export function backendShowsCode(backend: Pick<BackendHealth, "signIn">): boolean {
  return Boolean(backend.signIn?.url && backend.signIn.code);
}

/** Sign in's request: a Mac that takes pasted codes is asked for that; an older one keeps its own way. */
export function backendSignInAction(id: BackendID, signIn: Pick<BackendSignIn, "mode"> | undefined): BackendsAction {
  return signIn?.mode === "pasteCode" ? { action: "signIn", id, method: "code" } : { action: "signIn", id };
}

/**
 * The row's one sign-in line (as on the Mac and iPhone): none while a code shows, else the sign-in's own
 * message, else the Terminal hint while a terminal-only backend needs a sign-in.
 */
export function backendSignInLine(backend: Pick<BackendHealth, "state" | "signedIn" | "signIn">): string | null {
  const signIn = backend.signIn;
  if (!signIn || backendShowsCode(backend)) return null;
  if (signIn.message) return signIn.message;
  return signIn.mode === "terminal" && signIn.hint && backendOffersSignIn(backend) ? signIn.hint : null;
}

/** Every 1.5 s while a check, a device sign-in or a CLI update runs, otherwise every 8 s. */
export function backendsPollDelay(snapshot: Pick<BackendsSnapshot, "backends" | "github"> | null | undefined): number {
  const busy = (snapshot?.backends.some((backend) =>
    backend.checking === true || backendSignInPending(backend) || backend.update?.state === "updating") ?? false)
    || snapshot?.github?.checking === true;
  return busy ? 1500 : 8000;
}

/** What Settings' "GitHub on your Mac" row says (GitHubPresentation in Swift). */
export interface GitHubPresentation {
  detail: string;
  warning: boolean;
  button: string;
  /** Signed in, Sign In Again is the quieter choice. */
  prominent: boolean;
  buttonEnabled: boolean;
}

const GITHUB_NEUTRAL = "GitHub CLI (gh), shared by every backend";

/** `loaded` is false until the Mac's backends have answered once. Older Macs and unknown answers never read as signed out. */
export function githubPresentation(github: GitHubAuth | undefined, loaded: boolean): GitHubPresentation {
  const show = (detail: string, button: string, more: Partial<GitHubPresentation> = {}): GitHubPresentation =>
    ({ detail, button, warning: false, prominent: true, buttonEnabled: true, ...more });
  if (!loaded) return show("Checking GitHub on your Mac…", "Sign In…", { prominent: false });
  if (!github) return show(`${GITHUB_NEUTRAL}. Update Cantrip on your Mac to see who's signed in.`, "Sign In…", { prominent: false });
  const others = (github.accounts?.length ?? 0) - 1;
  switch (github.state) {
    case "signedIn":
      if (github.login) {
        const more = others > 0 ? ` (${others} more account${others === 1 ? "" : "s"})` : "";
        return show(`Signed in as ${github.login}${more}`, "Sign In Again…", { prominent: false });
      }
      break;
    case "needsSignIn":
      return show(`${github.login ? `${github.login}'s` : "The"} GitHub sign-in on your Mac has expired. Sign in again.`, "Sign In…", { warning: true });
    case "signedOut":
      return show("Not signed in. Pushes, pull requests and GitHub Builds need it.", "Sign In…", { warning: true });
    case "notInstalled":
      return show("The GitHub CLI (gh) isn't installed on your Mac. Install it there (brew install gh), then sign in.", "Sign In…",
        { warning: true, buttonEnabled: false });
  }
  if (github.checking) return show("Checking GitHub on your Mac…", "Sign In…", { prominent: false });
  return show(`Couldn't check GitHub on your Mac just now. ${GITHUB_NEUTRAL}.`, "Sign In…", { prominent: false });
}

/** A sign-in started here is still going: the Mac hasn't checked gh since it began. */
export function githubSignInWaiting(startedAt: number | null, checkedAt: string | undefined): boolean {
  if (startedAt === null) return false;
  const checked = checkedAt ? Date.parse(checkedAt) : Number.NaN;
  return Number.isNaN(checked) || checked < startedAt;
}

/** "8:41 PM" today, "Fri 6:31 PM" within a week either way, else "Oct 30, 2026, 8:41 PM"; null when unreadable. */
export function backendTime(iso: string | undefined, now = Date.now(), locale?: string): string | null {
  const date = iso ? new Date(iso) : null;
  if (!date || Number.isNaN(date.getTime())) return null;
  const time = date.toLocaleTimeString(locale, { hour: "numeric", minute: "2-digit" });
  if (date.toDateString() === new Date(now).toDateString()) return time;
  if (Math.abs(date.getTime() - now) < 6 * 86400_000) {
    return `${date.toLocaleDateString(locale, { weekday: "short" })} ${time}`;
  }
  return formatDateTime(date, locale);
}

export interface BackendLine {
  key: string;
  text: string;
  tone?: "warning";
}

/** The row's detail lines; `where` is "on the Mac" (Gateway) or "on this PC". */
export function backendLines(backend: BackendHealth, where: string, now = Date.now(), locale?: string): BackendLine[] {
  const lines: BackendLine[] = [];
  if (backend.summary) lines.push({ key: "summary", text: backend.summary });
  if (backend.state === "notInstalled") {
    lines.push({ key: "install", text: `Install ${backend.name} ${where} to use it.` });
  } else if (backend.path || backend.version) {
    lines.push({ key: "installed", text: `Installed: ${[backend.path, backend.version].filter(Boolean).join(" · ")}` });
  }
  const account = [backend.account, backend.authMethod, backend.plan].filter(Boolean);
  if (account.length) lines.push({ key: "account", text: `Account: ${account.join(" · ")}` });
  (backend.quota ?? []).forEach((quota, index) => {
    const used = typeof quota.usedPercent === "number" && Number.isFinite(quota.usedPercent)
      ? `${Math.round(Math.min(100, Math.max(0, quota.usedPercent)))}% used` : null;
    const reset = backendTime(quota.resetsAt, now, locale);
    const parts = [used, reset ? `resets ${reset}` : null].filter(Boolean);
    lines.push({ key: `quota${index}`, text: parts.length ? `${quota.name}: ${parts.join(" · ")}` : quota.name });
  });
  const success = backendTime(backend.lastSuccessAt, now, locale);
  if (success) lines.push({ key: "success", text: `Last successful run: ${success}` });
  if (backend.lastAuthError?.message) {
    const at = backendTime(backend.lastAuthError.at, now, locale);
    lines.push({ key: "authError", text: `Last sign-in error: ${backend.lastAuthError.message}${at ? ` (${at})` : ""}`, tone: "warning" });
  }
  // Why a check couldn't tell; any other state's summary already says what's wrong.
  if (backend.state === "unknown" && backend.problem && backend.problem !== backend.summary) {
    lines.push({ key: "problem", text: backend.problem, tone: "warning" });
  }
  const update = backendUpdateLine(backend.update, now, locale);
  if (update) lines.push(update);
  return lines;
}

/** What keeping the CLI current did last, or is waiting for; null for Macs before CLI updates. */
export function backendUpdateLine(update: BackendHealth["update"], now = Date.now(), locale?: string): BackendLine | null {
  if (!update) return null;
  if (update.state === "updating") return { key: "update", text: "Updating the CLI now…" };
  if (update.state === "waiting") return update.message ? { key: "update", text: update.message } : null;
  if (update.message) {
    const at = backendTime(update.at, now, locale);
    const warning = update.outcome === "rolledBack" || update.outcome === "failed";
    return { key: "update", text: `Last update: ${update.message}${at ? ` (${at})` : ""}`, ...(warning ? { tone: "warning" as const } : {}) };
  }
  return update.auto === false ? { key: "update", text: "Automatic updates are off" } : null;
}

/** The row's live status line: "Checking…", "Checked 8:41 PM" or "Not checked yet". */
export function backendCheckLine(backend: Pick<BackendHealth, "checking" | "checkedAt">, now = Date.now(), locale?: string): string {
  if (backend.checking) return "Checking…";
  const checked = backendTime(backend.checkedAt, now, locale);
  return checked ? `Checked ${checked}` : "Not checked yet";
}

/** What Runs On says under its devices. */
export function placementFooter(placement: TabPlacementResponse, device: TabDevice | undefined, busy: "working" | "checking" | null): string {
  if (device?.state === "moving" && placement.canStay) return `Moving to ${device.to ?? "the other device"} at its next step.`;
  if (device?.state === "moving") return `Moving to ${device.to ?? "the other device"}.${device.message ? ` ${device.message}…` : ""}`;
  if (placement.reason) return placement.reason;
  if (busy === "checking") return "This tab\u2019s checks are running. Wait until they are done, then move it.";
  if (busy) return "This tab is working. It moves at its next step and goes on there.";
  return "The tab moves with its conversation and its project, including changes you haven\u2019t committed. Ignored files stay where they are.";
}

// MARK: Background windows (CantripAgentWindows.swift)

export function agentWindowName(window: Pick<AgentWindow, "app" | "title">): string {
  return window.title === "" || window.title === window.app ? window.app : `${window.app} — ${window.title}`;
}

export function agentWindowsLabel(count: number): string {
  return count === 1 ? "1 background window" : `${count} background windows`;
}

export function agentWindowsEmpty(enabled: boolean): { title: string; text: string } {
  return enabled
    ? { title: "No Background Windows", text: "When an agent uses an app on the Mac, its window shows here live. Ask in a tab, for example: “Open Notes and find my packing list.”" }
    : { title: "Background Windows Are Off", text: "On the Mac, turn on “Let agents use Mac apps in background windows” in Cantrip's settings, under View Mac. It can only be turned on there." };
}

/** The picture as an image source; anything but a JPEG is refused. */
export function agentWindowPictureURL(picture: AgentWindowPicture): string {
  // "/9j/" is a JPEG's first three bytes (FF D8 FF) in base64.
  if (typeof picture?.jpeg !== "string" || picture.jpeg.length > 11_000_000 || !/^\/9j\/[A-Za-z0-9+/]+={0,2}$/.test(picture.jpeg)) throw new InvalidResponseError();
  return `data:image/jpeg;base64,${picture.jpeg}`;
}
